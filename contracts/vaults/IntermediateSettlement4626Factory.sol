// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IntermediateSettlement4626Hash} from "../interfaces/IIntermediateSettlement4626.sol";
import {IntermediateSettlement4626} from "./IntermediateSettlement4626.sol";

/// @notice Immutable runtime container for one STOP-prefixed creation-code shard.
contract IntermediateSettlement4626InitCodeStore {
    constructor(bytes memory payload) {
        bytes memory stored = bytes.concat(hex"00", payload);
        assembly ("memory-safe") {
            return(add(stored, 0x20), mload(stored))
        }
    }
}

/// @notice Permissionless ownerless CREATE2 construction for one intermediate-settlement ABI family.
/// @dev Deployment does not certify converter policy; production activation requires canonical direct,
///      immutable, fixed-policy converter provenance outside this dormant factory.
contract IntermediateSettlement4626Factory {
    uint8 private constant _CAPABILITIES = 0x01;
    bytes32 private constant _FINALITY_PROFILE_HASH = keccak256(
        "membrane.intermediate-settlement.request(uint256):(uint256).claim(uint256,address).status(address,uint256):(uint256,bool).converter.inputAsset().outputAsset().convert(uint256,address):(uint256).native-terminal.all-outstanding.wrapper-only-native-progress.direct-immutable-fixed-policy.v1"
    );

    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error ZeroAddress();
    error InvalidInitCodeStore(address store, uint256 length, bytes32 codehash);
    error InvalidTemplate(uint256 expectedLength, uint256 actualLength, bytes32 expectedHash, bytes32 actualHash);
    error InitCodeTooLarge(uint256 length);
    error DeployFailed();
    error TerminalAlreadyExists(bytes32 configurationHash, address terminal);

    bytes32 public immutable familyId;
    uint64 public immutable familyVersion;
    uint8 public immutable capabilities;
    bytes32 public immutable finalityProfileHash;

    address public immutable initCodeStore;
    address public immutable initCodeStoreTail;
    uint256 public immutable initCodeStorePayloadLength;
    uint256 public immutable initCodeStoreTailPayloadLength;
    bytes32 public immutable initCodeStoreCodehash;
    bytes32 public immutable initCodeStoreTailCodehash;
    uint256 public immutable childCreationCodeLength;
    bytes32 public immutable childCreationCodeHash;

    mapping(bytes32 configurationHash => address terminal) private _terminalFor;
    mapping(address terminal => bytes32 configurationHash) public terminalConfigurationHash;
    mapping(address terminal => bytes32 runtimeCodehash) public terminalRuntimeCodehash;
    address[] public allTerminals;

    event TerminalCreated(
        address indexed terminal,
        bytes32 indexed configurationHash,
        address indexed creator,
        address controller,
        address venue,
        address converter,
        address intermediateAsset,
        address terminalAsset
    );

    constructor(bytes32 familyId_, uint64 familyVersion_, address headStore_, address tailStore_) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        if (headStore_ == address(0) || tailStore_ == address(0)) revert ZeroAddress();

        uint256 headCodeLength = headStore_.code.length;
        uint256 tailCodeLength = tailStore_.code.length;
        bytes32 headHash = headStore_.codehash;
        bytes32 tailHash = tailStore_.codehash;
        if (headCodeLength <= 1 || !_hasStopSentinel(headStore_)) {
            revert InvalidInitCodeStore(headStore_, headCodeLength, headHash);
        }
        if (tailCodeLength <= 1 || !_hasStopSentinel(tailStore_)) {
            revert InvalidInitCodeStore(tailStore_, tailCodeLength, tailHash);
        }

        uint256 headPayloadLength = headCodeLength - 1;
        uint256 tailPayloadLength = tailCodeLength - 1;
        uint256 actualLength = headPayloadLength + tailPayloadLength;
        bytes memory reconstructed = _copyUnchecked(headStore_, tailStore_, headPayloadLength, tailPayloadLength);
        bytes memory expected = type(IntermediateSettlement4626).creationCode;
        bytes32 actualHash = keccak256(reconstructed);
        bytes32 expectedHash = keccak256(expected);
        if (actualLength != expected.length || actualHash != expectedHash) {
            revert InvalidTemplate(expected.length, actualLength, expectedHash, actualHash);
        }

        familyId = familyId_;
        familyVersion = familyVersion_;
        capabilities = _CAPABILITIES;
        finalityProfileHash = _FINALITY_PROFILE_HASH;
        initCodeStore = headStore_;
        initCodeStoreTail = tailStore_;
        initCodeStorePayloadLength = headPayloadLength;
        initCodeStoreTailPayloadLength = tailPayloadLength;
        initCodeStoreCodehash = headHash;
        initCodeStoreTailCodehash = tailHash;
        childCreationCodeLength = actualLength;
        childCreationCodeHash = actualHash;
    }

    function createTerminal(
        address controller,
        address venue,
        address converter,
        address intermediateAsset,
        address terminalAsset
    ) external returns (address child) {
        bytes32 configHash = configurationHash(controller, venue, converter, intermediateAsset, terminalAsset);
        address existing = _terminalFor[configHash];
        if (existing != address(0)) revert TerminalAlreadyExists(configHash, existing);
        bytes memory initCode = _childInitCode(controller, venue, converter, intermediateAsset, terminalAsset);
        assembly ("memory-safe") {
            child := create2(0, add(initCode, 0x20), mload(initCode), configHash)
        }
        if (child == address(0)) revert DeployFailed();
        _terminalFor[configHash] = child;
        terminalConfigurationHash[child] = configHash;
        terminalRuntimeCodehash[child] = child.codehash;
        allTerminals.push(child);
        emit TerminalCreated(
            child, configHash, msg.sender, controller, venue, converter, intermediateAsset, terminalAsset
        );
    }

    function predictTerminal(
        address controller,
        address venue,
        address converter,
        address intermediateAsset,
        address terminalAsset
    ) external view returns (address predicted) {
        bytes32 configHash = configurationHash(controller, venue, converter, intermediateAsset, terminalAsset);
        bytes32 initCodeHash = keccak256(_childInitCode(controller, venue, converter, intermediateAsset, terminalAsset));
        predicted = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), configHash, initCodeHash))))
        );
    }

    function configurationHash(
        address controller,
        address venue,
        address converter,
        address intermediateAsset,
        address terminalAsset
    ) public view returns (bytes32) {
        return IntermediateSettlement4626Hash.configurationHash(
            familyId,
            familyVersion,
            controller,
            venue,
            converter,
            terminalAsset,
            intermediateAsset,
            capabilities,
            finalityProfileHash
        );
    }

    function terminalFor(bytes32 configHash) external view returns (address) {
        return _terminalFor[configHash];
    }

    function isFactoryTerminal(address candidate) external view returns (bool) {
        bytes32 configHash = terminalConfigurationHash[candidate];
        bytes32 runtimeHash = terminalRuntimeCodehash[candidate];
        return candidate != address(0) && runtimeHash != bytes32(0) && _terminalFor[configHash] == candidate
            && candidate.codehash == runtimeHash;
    }

    function allTerminalsLength() external view returns (uint256) {
        return allTerminals.length;
    }

    function _childInitCode(
        address controller,
        address venue,
        address converter,
        address intermediateAsset,
        address terminalAsset
    ) private view returns (bytes memory initCode) {
        bytes memory template = _checkedTemplate();
        bytes memory args = abi.encode(
            familyId,
            familyVersion,
            controller,
            venue,
            converter,
            intermediateAsset,
            terminalAsset,
            capabilities,
            finalityProfileHash
        );
        uint256 length = template.length + args.length;
        if (length > 49_152) revert InitCodeTooLarge(length);
        initCode = bytes.concat(template, args);
    }

    function _checkedTemplate() private view returns (bytes memory template) {
        address head = initCodeStore;
        address tail = initCodeStoreTail;
        uint256 headPayloadLength = initCodeStorePayloadLength;
        uint256 tailPayloadLength = initCodeStoreTailPayloadLength;
        if (
            head.code.length != headPayloadLength + 1 || head.codehash != initCodeStoreCodehash
                || !_hasStopSentinel(head)
        ) revert InvalidInitCodeStore(head, head.code.length, head.codehash);
        if (
            tail.code.length != tailPayloadLength + 1 || tail.codehash != initCodeStoreTailCodehash
                || !_hasStopSentinel(tail)
        ) revert InvalidInitCodeStore(tail, tail.code.length, tail.codehash);
        template = _copyUnchecked(head, tail, headPayloadLength, tailPayloadLength);
        bytes32 actualHash = keccak256(template);
        if (template.length != childCreationCodeLength || actualHash != childCreationCodeHash) {
            revert InvalidTemplate(childCreationCodeLength, template.length, childCreationCodeHash, actualHash);
        }
    }

    function _copyUnchecked(address head, address tail, uint256 headLength, uint256 tailLength)
        private
        view
        returns (bytes memory template)
    {
        template = new bytes(headLength + tailLength);
        assembly ("memory-safe") {
            extcodecopy(head, add(template, 0x20), 1, headLength)
            extcodecopy(tail, add(add(template, 0x20), headLength), 1, tailLength)
        }
    }

    function _hasStopSentinel(address store) private view returns (bool ok) {
        uint256 first;
        assembly ("memory-safe") {
            extcodecopy(store, 0, 0, 1)
            first := byte(0, mload(0))
        }
        ok = first == 0;
    }
}
