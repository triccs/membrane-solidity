// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {IDirectVenueFamilyBinding} from "../contracts/interfaces/IDirectVenueFamilyBinding.sol";
import {DirectVenueFamilyBinding} from "../contracts/vaults/DirectVenueFamilyBinding.sol";
import {DirectVenueFamilyFactory} from "../contracts/vaults/DirectVenueFamilyFactory.sol";

contract DirectVenueCodeFact {}

contract DirectVenueBindingDeployer {
    function deploy(
        bytes32 familyId,
        uint64 familyVersion,
        address venue,
        address terminalAsset,
        address intermediateAsset,
        address bridgeAsset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) external returns (address) {
        return address(
            new DirectVenueFamilyBinding(
                familyId,
                familyVersion,
                venue,
                terminalAsset,
                intermediateAsset,
                bridgeAsset,
                capabilities,
                finalityProfileHash
            )
        );
    }
}

contract DirectVenueFamilyFactoryTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("direct-family-test");
    uint64 internal constant FAMILY_VERSION = 3;
    uint8 internal constant CAPABILITIES = 0xa5;
    bytes32 internal constant FINALITY_PROFILE_HASH = keccak256("finality-profile-facts");

    address internal constant CREATOR = address(0xC7EA704);
    address internal constant CODELESS = address(0xC0DE1E55);

    DirectVenueFamilyFactory internal factory;
    DirectVenueCodeFact internal venue;
    DirectVenueCodeFact internal terminalAsset;
    DirectVenueCodeFact internal intermediateAsset;
    DirectVenueCodeFact internal bridgeAsset;

    function setUp() public {
        venue = new DirectVenueCodeFact();
        terminalAsset = new DirectVenueCodeFact();
        intermediateAsset = new DirectVenueCodeFact();
        bridgeAsset = new DirectVenueCodeFact();
        factory = new DirectVenueFamilyFactory(FAMILY_ID, FAMILY_VERSION, CAPABILITIES, FINALITY_PROFILE_HASH);
    }

    function test_PermissionlessCreateMatchesPredictionAndIndependentCreate2Formula() public {
        address predicted = factory.predictBinding(
            address(venue), address(terminalAsset), address(intermediateAsset), address(bridgeAsset)
        );
        bytes32 configHash = factory.configurationHash(
            address(venue), address(terminalAsset), address(intermediateAsset), address(bridgeAsset)
        );
        bytes32 independentlyHashedConfig = keccak256(
            abi.encode(
                keccak256("membrane.direct-venue-family-binding.configuration.v1"),
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(DirectVenueFamilyBinding).creationCode,
                abi.encode(
                    FAMILY_ID,
                    FAMILY_VERSION,
                    address(venue),
                    address(terminalAsset),
                    address(intermediateAsset),
                    address(bridgeAsset),
                    CAPABILITIES,
                    FINALITY_PROFILE_HASH
                )
            )
        );
        address independentlyPredicted = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(factory), configHash, initCodeHash))))
        );

        assertEq(configHash, independentlyHashedConfig);
        assertEq(predicted, independentlyPredicted);
        vm.prank(CREATOR);
        address child = factory.createBinding(
            address(venue), address(terminalAsset), address(intermediateAsset), address(bridgeAsset)
        );

        assertEq(child, predicted);
        assertTrue(factory.isFactoryBinding(child));
        assertEq(factory.bindingFor(configHash), child);
        assertEq(factory.allBindings(0), child);
        assertEq(factory.allBindingsLength(), 1);
    }

    function test_DuplicateConfigurationRejectedWithoutDoubleEnumeration() public {
        address child = _createDefault(factory);
        bytes32 configHash = DirectVenueFamilyBinding(child).configurationHash();

        vm.expectRevert(
            abi.encodeWithSelector(DirectVenueFamilyFactory.BindingAlreadyExists.selector, configHash, child)
        );
        _createDefault(factory);

        assertEq(factory.bindingFor(configHash), child);
        assertEq(factory.allBindingsLength(), 1);
    }

    function test_DifferentConfigurationsHaveDistinctHashesAddressesAndMappings() public {
        address first = _createDefault(factory);
        DirectVenueCodeFact secondVenue = new DirectVenueCodeFact();
        address second = factory.createBinding(
            address(secondVenue), address(terminalAsset), address(intermediateAsset), address(bridgeAsset)
        );

        bytes32 firstHash = DirectVenueFamilyBinding(first).configurationHash();
        bytes32 secondHash = DirectVenueFamilyBinding(second).configurationHash();
        assertNotEq(firstHash, secondHash);
        assertNotEq(first, second);
        assertEq(factory.bindingFor(firstHash), first);
        assertEq(factory.bindingFor(secondHash), second);
        assertEq(factory.allBindingsLength(), 2);
    }

    function test_RequiredAndNonzeroOptionalAddressesMustHaveCode() public {
        vm.expectRevert(abi.encodeWithSelector(DirectVenueFamilyBinding.AddressHasNoCode.selector, CODELESS));
        factory.createBinding(CODELESS, address(terminalAsset), address(0), address(0));

        vm.expectRevert(abi.encodeWithSelector(DirectVenueFamilyBinding.AddressHasNoCode.selector, CODELESS));
        factory.createBinding(address(venue), CODELESS, address(0), address(0));

        vm.expectRevert(abi.encodeWithSelector(DirectVenueFamilyBinding.AddressHasNoCode.selector, CODELESS));
        factory.createBinding(address(venue), address(terminalAsset), CODELESS, address(0));

        vm.expectRevert(abi.encodeWithSelector(DirectVenueFamilyBinding.AddressHasNoCode.selector, CODELESS));
        factory.createBinding(address(venue), address(terminalAsset), address(0), CODELESS);

        address child = factory.createBinding(address(venue), address(terminalAsset), address(0), address(0));
        assertTrue(factory.isFactoryBinding(child));
        assertEq(DirectVenueFamilyBinding(child).intermediateAsset(), address(0));
        assertEq(DirectVenueFamilyBinding(child).bridgeAsset(), address(0));
    }

    function test_FactoryRejectsAmbiguousFamilyFacts() public {
        vm.expectRevert(DirectVenueFamilyFactory.ZeroFamilyId.selector);
        new DirectVenueFamilyFactory(bytes32(0), FAMILY_VERSION, CAPABILITIES, FINALITY_PROFILE_HASH);

        vm.expectRevert(DirectVenueFamilyFactory.ZeroFamilyVersion.selector);
        new DirectVenueFamilyFactory(FAMILY_ID, 0, CAPABILITIES, FINALITY_PROFILE_HASH);

        vm.expectRevert(DirectVenueFamilyFactory.ZeroCapabilities.selector);
        new DirectVenueFamilyFactory(FAMILY_ID, FAMILY_VERSION, 0, FINALITY_PROFILE_HASH);

        vm.expectRevert(DirectVenueFamilyFactory.ZeroFinalityProfileHash.selector);
        new DirectVenueFamilyFactory(FAMILY_ID, FAMILY_VERSION, CAPABILITIES, bytes32(0));
    }

    function test_ExactBindingMappingAndRuntimeCodehashAgreement() public {
        address childAddress = _createDefault(factory);
        DirectVenueFamilyBinding child = DirectVenueFamilyBinding(childAddress);
        bytes32 configHash = factory.configurationHash(
            address(venue), address(terminalAsset), address(intermediateAsset), address(bridgeAsset)
        );
        IDirectVenueFamilyBinding.Binding memory expected = _expectedBinding(address(factory), configHash);
        IDirectVenueFamilyBinding.Binding memory actual = child.binding();

        assertEq(actual.factory, expected.factory);
        assertEq(actual.familyId, expected.familyId);
        assertEq(actual.familyVersion, expected.familyVersion);
        assertEq(actual.venue, expected.venue);
        assertEq(actual.terminalAsset, expected.terminalAsset);
        assertEq(actual.intermediateAsset, expected.intermediateAsset);
        assertEq(actual.bridgeAsset, expected.bridgeAsset);
        assertEq(actual.capabilities, expected.capabilities);
        assertEq(actual.finalityProfileHash, expected.finalityProfileHash);
        assertEq(actual.configurationHash, expected.configurationHash);
        assertTrue(child.conforms(expected));

        assertEq(factory.familyId(), FAMILY_ID);
        assertEq(factory.familyVersion(), FAMILY_VERSION);
        assertEq(factory.capabilities(), CAPABILITIES);
        assertEq(factory.finalityProfileHash(), FINALITY_PROFILE_HASH);
        assertEq(factory.bindingFor(configHash), childAddress);
        assertEq(factory.bindingConfigurationHash(childAddress), configHash);
        assertEq(factory.bindingRuntimeCodehash(childAddress), childAddress.codehash);
        assertTrue(factory.isFactoryBinding(childAddress));

        bytes memory originalRuntime = childAddress.code;
        vm.etch(childAddress, hex"00");
        assertFalse(factory.isFactoryBinding(childAddress));
        vm.etch(childAddress, originalRuntime);
        assertTrue(factory.isFactoryBinding(childAddress));
    }

    function test_ConformsRequiresEveryExactFact() public {
        DirectVenueFamilyBinding child = DirectVenueFamilyBinding(_createDefault(factory));
        IDirectVenueFamilyBinding.Binding memory expected = child.binding();

        expected.factory = address(0xBAD1);
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.familyId = bytes32(uint256(1));
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.familyVersion++;
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.venue = address(0xBAD2);
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.terminalAsset = address(0xBAD3);
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.intermediateAsset = address(0xBAD4);
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.bridgeAsset = address(0xBAD5);
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.capabilities ^= 1;
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.finalityProfileHash = bytes32(uint256(2));
        assertFalse(child.conforms(expected));
        expected = child.binding();
        expected.configurationHash = bytes32(uint256(3));
        assertFalse(child.conforms(expected));
    }

    function test_ForeignFactoryChildWithEqualSemanticConfigIsNotCanonicalHere() public {
        DirectVenueFamilyFactory foreignFactory =
            new DirectVenueFamilyFactory(FAMILY_ID, FAMILY_VERSION, CAPABILITIES, FINALITY_PROFILE_HASH);
        address canonicalChild = _createDefault(factory);
        address foreignChild = _createDefault(foreignFactory);
        bytes32 semanticConfig = DirectVenueFamilyBinding(canonicalChild).configurationHash();

        assertEq(DirectVenueFamilyBinding(foreignChild).configurationHash(), semanticConfig);
        assertEq(DirectVenueFamilyBinding(canonicalChild).factory(), address(factory));
        assertEq(DirectVenueFamilyBinding(foreignChild).factory(), address(foreignFactory));
        assertTrue(factory.isFactoryBinding(canonicalChild));
        assertFalse(factory.isFactoryBinding(foreignChild));
        assertTrue(foreignFactory.isFactoryBinding(foreignChild));
        assertEq(factory.bindingFor(semanticConfig), canonicalChild);
        assertNotEq(canonicalChild.codehash, foreignChild.codehash);
        assertFalse(DirectVenueFamilyBinding(foreignChild).conforms(_expectedBinding(address(factory), semanticConfig)));
    }

    function test_DirectConstructorLookalikeSelfAttestationIsNotCanonical() public {
        address canonicalChild = _createDefault(factory);
        DirectVenueBindingDeployer rogueDeployer = new DirectVenueBindingDeployer();
        address lookalike = _deployRaw(
            rogueDeployer,
            FAMILY_ID,
            FAMILY_VERSION,
            address(venue),
            address(terminalAsset),
            address(intermediateAsset),
            address(bridgeAsset),
            CAPABILITIES,
            FINALITY_PROFILE_HASH
        );
        DirectVenueFamilyBinding rogue = DirectVenueFamilyBinding(lookalike);
        bytes32 configHash = DirectVenueFamilyBinding(canonicalChild).configurationHash();

        assertEq(rogue.configurationHash(), configHash);
        assertTrue(rogue.conforms(_expectedBinding(address(rogueDeployer), configHash)));
        assertFalse(factory.isFactoryBinding(lookalike));
        assertEq(factory.bindingFor(configHash), canonicalChild);
    }

    function test_EveryImmutableMutationChangesRuntimeCodehash() public {
        DirectVenueBindingDeployer deployer = new DirectVenueBindingDeployer();
        DirectVenueBindingDeployer otherDeployer = new DirectVenueBindingDeployer();
        DirectVenueCodeFact alternate = new DirectVenueCodeFact();
        address baseline = _deployRaw(
            deployer,
            FAMILY_ID,
            FAMILY_VERSION,
            address(venue),
            address(terminalAsset),
            address(intermediateAsset),
            address(bridgeAsset),
            CAPABILITIES,
            FINALITY_PROFILE_HASH
        );
        bytes32 baselineHash = baseline.codehash;

        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                otherDeployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                keccak256("other-family"),
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION + 1,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(alternate),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(alternate),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(alternate),
                address(bridgeAsset),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(alternate),
                CAPABILITIES,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES ^ 1,
                FINALITY_PROFILE_HASH
            )
        );
        _assertDifferentRuntime(
            baselineHash,
            _deployRaw(
                deployer,
                FAMILY_ID,
                FAMILY_VERSION,
                address(venue),
                address(terminalAsset),
                address(intermediateAsset),
                address(bridgeAsset),
                CAPABILITIES,
                keccak256("other-finality-profile")
            )
        );
    }

    function test_ConstructorFailureLeavesAllFactoryStateUntouchedAndSameConfigCanRetry() public {
        bytes32 configHash =
            factory.configurationHash(address(venue), CODELESS, address(intermediateAsset), address(bridgeAsset));
        address predicted =
            factory.predictBinding(address(venue), CODELESS, address(intermediateAsset), address(bridgeAsset));
        uint256 lengthBefore = factory.allBindingsLength();

        vm.expectRevert(abi.encodeWithSelector(DirectVenueFamilyBinding.AddressHasNoCode.selector, CODELESS));
        factory.createBinding(address(venue), CODELESS, address(intermediateAsset), address(bridgeAsset));

        assertEq(factory.allBindingsLength(), lengthBefore);
        assertEq(factory.bindingFor(configHash), address(0));
        assertEq(factory.bindingConfigurationHash(predicted), bytes32(0));
        assertEq(factory.bindingRuntimeCodehash(predicted), bytes32(0));
        assertEq(predicted.code.length, 0);
        assertFalse(factory.isFactoryBinding(predicted));

        vm.etch(CODELESS, type(DirectVenueCodeFact).runtimeCode);
        address retried =
            factory.createBinding(address(venue), CODELESS, address(intermediateAsset), address(bridgeAsset));
        assertEq(retried, predicted);
        assertTrue(factory.isFactoryBinding(retried));
    }

    function test_NoAdminInitializationUpgradeOrCloneRuntimeSurface() public {
        address child = _createDefault(factory);
        bytes[] memory forbiddenCalls = new bytes[](11);
        forbiddenCalls[0] = abi.encodeWithSignature("owner()");
        forbiddenCalls[1] = abi.encodeWithSignature("transferOwnership(address)", address(this));
        forbiddenCalls[2] = abi.encodeWithSignature("renounceOwnership()");
        forbiddenCalls[3] = abi.encodeWithSignature("initialize()");
        forbiddenCalls[4] = abi.encodeWithSignature("initialize(bytes)", bytes(""));
        forbiddenCalls[5] = abi.encodeWithSignature("upgradeTo(address)", address(this));
        forbiddenCalls[6] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(this), bytes(""));
        forbiddenCalls[7] = abi.encodeWithSignature("implementation()");
        forbiddenCalls[8] = abi.encodeWithSignature("freeze()");
        forbiddenCalls[9] = abi.encodeWithSignature("setAdmin(address)", address(this));
        forbiddenCalls[10] = abi.encodeWithSignature("clone(address,bytes32)", address(this), bytes32(0));

        for (uint256 i; i < forbiddenCalls.length; ++i) {
            (bool factoryOk,) = address(factory).call(forbiddenCalls[i]);
            (bool childOk,) = child.call(forbiddenCalls[i]);
            assertFalse(factoryOk, "forbidden factory selector is callable");
            assertFalse(childOk, "forbidden child selector is callable");
        }
    }

    function test_ExactAbiAllowlistAndNoFallbackOrReceive() public {
        address child = _createDefault(factory);
        bytes4[] memory factorySelectors = new bytes4[](13);
        factorySelectors[0] = bytes4(keccak256("allBindings(uint256)"));
        factorySelectors[1] = bytes4(keccak256("allBindingsLength()"));
        factorySelectors[2] = bytes4(keccak256("bindingConfigurationHash(address)"));
        factorySelectors[3] = bytes4(keccak256("bindingFor(bytes32)"));
        factorySelectors[4] = bytes4(keccak256("bindingRuntimeCodehash(address)"));
        factorySelectors[5] = bytes4(keccak256("capabilities()"));
        factorySelectors[6] = bytes4(keccak256("configurationHash(address,address,address,address)"));
        factorySelectors[7] = bytes4(keccak256("createBinding(address,address,address,address)"));
        factorySelectors[8] = bytes4(keccak256("familyId()"));
        factorySelectors[9] = bytes4(keccak256("familyVersion()"));
        factorySelectors[10] = bytes4(keccak256("finalityProfileHash()"));
        factorySelectors[11] = bytes4(keccak256("isFactoryBinding(address)"));
        factorySelectors[12] = bytes4(keccak256("predictBinding(address,address,address,address)"));

        bytes4[] memory childSelectors = new bytes4[](12);
        childSelectors[0] = IDirectVenueFamilyBinding.binding.selector;
        childSelectors[1] = IDirectVenueFamilyBinding.bridgeAsset.selector;
        childSelectors[2] = IDirectVenueFamilyBinding.capabilities.selector;
        childSelectors[3] = IDirectVenueFamilyBinding.configurationHash.selector;
        childSelectors[4] = IDirectVenueFamilyBinding.conforms.selector;
        childSelectors[5] = IDirectVenueFamilyBinding.factory.selector;
        childSelectors[6] = IDirectVenueFamilyBinding.familyId.selector;
        childSelectors[7] = IDirectVenueFamilyBinding.familyVersion.selector;
        childSelectors[8] = IDirectVenueFamilyBinding.finalityProfileHash.selector;
        childSelectors[9] = IDirectVenueFamilyBinding.intermediateAsset.selector;
        childSelectors[10] = IDirectVenueFamilyBinding.terminalAsset.selector;
        childSelectors[11] = IDirectVenueFamilyBinding.venue.selector;

        _assertExactDispatcherSelectors(address(factory).code, factorySelectors);
        _assertExactDispatcherSelectors(child.code, childSelectors);

        (bool factoryEmpty,) = address(factory).call("");
        (bool childEmpty,) = child.call("");
        assertFalse(factoryEmpty, "factory fallback exists");
        assertFalse(childEmpty, "child fallback exists");
        vm.deal(address(this), 2);
        (bool factoryReceive,) = address(factory).call{value: 1}("");
        (bool childReceive,) = child.call{value: 1}("");
        assertFalse(factoryReceive, "factory receive exists");
        assertFalse(childReceive, "child receive exists");
    }

    function _createDefault(DirectVenueFamilyFactory targetFactory) internal returns (address) {
        return targetFactory.createBinding(
            address(venue), address(terminalAsset), address(intermediateAsset), address(bridgeAsset)
        );
    }

    function _expectedBinding(address expectedFactory, bytes32 configHash)
        internal
        view
        returns (IDirectVenueFamilyBinding.Binding memory)
    {
        return IDirectVenueFamilyBinding.Binding({
            factory: expectedFactory,
            familyId: FAMILY_ID,
            familyVersion: FAMILY_VERSION,
            venue: address(venue),
            terminalAsset: address(terminalAsset),
            intermediateAsset: address(intermediateAsset),
            bridgeAsset: address(bridgeAsset),
            capabilities: CAPABILITIES,
            finalityProfileHash: FINALITY_PROFILE_HASH,
            configurationHash: configHash
        });
    }

    function _deployRaw(
        DirectVenueBindingDeployer deployer,
        bytes32 familyId,
        uint64 familyVersion,
        address venue_,
        address terminalAsset_,
        address intermediateAsset_,
        address bridgeAsset_,
        uint8 capabilities_,
        bytes32 finalityProfileHash_
    ) internal returns (address) {
        return deployer.deploy(
            familyId,
            familyVersion,
            venue_,
            terminalAsset_,
            intermediateAsset_,
            bridgeAsset_,
            capabilities_,
            finalityProfileHash_
        );
    }

    function _assertDifferentRuntime(bytes32 baselineHash, address candidate) internal view {
        assertNotEq(baselineHash, candidate.codehash);
    }

    /// @dev Solc emits each external selector in the dispatcher as PUSH4 <selector> EQ.
    ///      Counting and allowlisting those entries catches any added function, including arbitrary execution hooks.
    function _assertExactDispatcherSelectors(bytes memory runtime, bytes4[] memory expected) internal pure {
        bool[] memory seen = new bool[](expected.length);
        uint256 dispatcherSelectorCount;
        uint256 dispatcherEnd;
        uint256 rejectBlocks;
        for (uint256 i; i + 3 < runtime.length; ++i) {
            if (
                runtime[i] == bytes1(0x5f) && runtime[i + 1] == bytes1(0x80) && runtime[i + 2] == bytes1(0xfd)
                    && runtime[i + 3] == bytes1(0x5b)
            ) {
                if (++rejectBlocks == 2) {
                    dispatcherEnd = i;
                    break;
                }
            }
        }
        assertNotEq(dispatcherEnd, 0, "dispatcher boundary missing");
        for (uint256 i; i + 5 < dispatcherEnd; ++i) {
            if (runtime[i] != bytes1(0x63) || runtime[i + 5] != bytes1(0x14)) continue;
            bytes4 selector;
            assembly ("memory-safe") {
                selector := mload(add(add(runtime, 0x21), i))
            }
            bool permitted;
            for (uint256 j; j < expected.length; ++j) {
                if (selector != expected[j]) continue;
                assertFalse(seen[j], "duplicate dispatcher selector");
                seen[j] = true;
                permitted = true;
                break;
            }
            assertTrue(permitted, "unexpected dispatcher selector");
            ++dispatcherSelectorCount;
        }
        assertEq(dispatcherSelectorCount, expected.length, "dispatcher selector count");
        for (uint256 i; i < seen.length; ++i) {
            assertTrue(seen[i], "allowed selector missing");
        }
    }
}
