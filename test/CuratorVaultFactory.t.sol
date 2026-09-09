// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";

/// @dev Minimal mintable ERC20 — CDT / deposit-asset stand-in.
contract MockToken is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @title CuratorVaultFactoryTest
/// @notice Creation, recognition mapping, CREATE2 salt determinism, and the
///         full-args event for the constructor-based curator-vault factory.
contract CuratorVaultFactoryTest is Test {
    CuratorVaultFactory internal factory;
    MockToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant REGISTRY = address(0x5E6157);
    address internal constant REVDIST = address(0xDDDD);
    address internal constant DRAW = address(0xD4A9);
    address internal constant CREATOR = address(0xC7EA704);

    event CuratorVaultCreated(
        address indexed vault,
        address indexed creator,
        bytes32 indexed salt,
        CuratorVault.CoreParams params
    );

    function setUp() public {
        factory = new CuratorVaultFactory();
        cdt = new MockToken("CDT", "CDT");
    }

    /// @dev A valid CDT-instance CoreParams (asset == cdt ⇒ drawTracker may be
    ///      zero; here we still pass a non-zero one for realism).
    function _params() internal view returns (CuratorVault.CoreParams memory p) {
        p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(cdt),
            name: "Curator CDT Vault",
            symbol: "cvCDT",
            cdt: address(cdt),
            registry: REGISTRY,
            drawTracker: DRAW,
            revenueDistributor: REVDIST,
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
    }

    // ================================================================
    // Creation + recognition mapping
    // ================================================================

    function test_Create_DeploysAndRecognizes() public {
        CuratorVault.CoreParams memory p = _params();
        vm.prank(CREATOR);
        address vault = factory.createCuratorVault(p, bytes32(uint256(1)));

        assertTrue(vault != address(0));
        assertTrue(factory.isCuratorVault(vault));
        // isFactoryVault alias — the CuratorRegistry.IFactoryView gate.
        assertTrue(factory.isFactoryVault(vault));
        assertEq(factory.allVaultsLength(), 1);
        assertEq(factory.allVaults(0), vault);

        // Constructor wiring landed as immutables (byte-identical template).
        CuratorVault cv = CuratorVault(vault);
        assertEq(cv.owner(), OWNER);
        assertEq(cv.asset(), address(cdt));
        assertEq(address(cv.registry()), REGISTRY);
        assertEq(cv.revenueDistributor(), REVDIST);
        assertEq(cv.timelock(), 1 days);
        assertEq(cv.bufferTargetWad(), 1e17);
    }

    function test_InitCodeStore_IsExactAndBounded() public {
        address store = address(factory.curatorVaultInitCodeStore());
        address tailStore = address(factory.curatorVaultInitCodeStoreTail());
        bytes memory expected = type(CuratorVault).creationCode;
        bytes memory headCode = store.code;
        bytes memory tailCode = tailStore.code;
        assertEq(uint8(headCode[0]), 0, "head shard lacks EIP-3541 sentinel");
        assertEq(uint8(tailCode[0]), 0, "tail shard lacks EIP-3541 sentinel");

        uint256 headLength = headCode.length - 1;
        uint256 tailLength = tailCode.length - 1;
        bytes memory reconstructed = new bytes(headLength + tailLength);
        assembly ("memory-safe") {
            extcodecopy(store, add(reconstructed, 0x20), 1, headLength)
            extcodecopy(tailStore, add(add(reconstructed, 0x20), headLength), 1, tailLength)
        }
        assertEq(reconstructed.length, expected.length, "reconstructed initcode length");
        assertEq(keccak256(reconstructed), keccak256(expected), "reconstructed initcode hash");
        assertLt(store.code.length, 24_576, "initcode store exceeds EIP-170");
        assertLt(tailStore.code.length, 24_576, "tail initcode store exceeds EIP-170");
        assertLt(address(factory).code.length, 24_576, "base factory exceeds EIP-170");
        assertLt(
            type(CuratorVaultFactory).creationCode.length,
            49_152,
            "factory initcode exceeds EIP-3860"
        );
    }

    function test_Recognition_UnknownAddressNotRecognized() public view {
        assertFalse(factory.isCuratorVault(address(0xBEEF)));
        assertFalse(factory.isFactoryVault(address(0xBEEF)));
    }

    function test_Create_TwoDistinctSaltsTwoVaults() public {
        address v1 = factory.createCuratorVault(_params(), bytes32(uint256(1)));
        address v2 = factory.createCuratorVault(_params(), bytes32(uint256(2)));
        assertTrue(v1 != v2);
        assertTrue(factory.isCuratorVault(v1));
        assertTrue(factory.isCuratorVault(v2));
        assertEq(factory.allVaultsLength(), 2);
    }

    // ================================================================
    // CREATE2 salt determinism
    // ================================================================

    function test_Predict_MatchesDeployedAddress() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = keccak256("deterministic");
        address predicted = factory.predictCuratorVault(p, salt);

        address actual = factory.createCuratorVault(p, salt);
        assertEq(actual, predicted);
    }

    function test_Predict_MatchesIndependentFactoryAddressFormula() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = keccak256("independent-factory-address-formula");
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(CuratorVault).creationCode, abi.encode(p)));
        address independentlyPredicted = address(
            uint160(
                uint256(
                    keccak256(abi.encodePacked(bytes1(0xff), address(factory), salt, initCodeHash))
                )
            )
        );
        assertEq(factory.predictCuratorVault(p, salt), independentlyPredicted);
    }

    function test_Predict_SaltChangesAddress() public view {
        CuratorVault.CoreParams memory p = _params();
        address a = factory.predictCuratorVault(p, bytes32(uint256(7)));
        address b = factory.predictCuratorVault(p, bytes32(uint256(8)));
        assertTrue(a != b);
    }

    function test_OversizedConstructorStringsRejectForPredictAndCreate() public {
        CuratorVault.CoreParams memory p = _params();
        p.name = new string(20_000);
        vm.expectPartialRevert(CuratorVaultFactory.InitCodeTooLarge.selector);
        factory.predictCuratorVault(p, bytes32(uint256(77)));
        vm.expectPartialRevert(CuratorVaultFactory.InitCodeTooLarge.selector);
        factory.createCuratorVault(p, bytes32(uint256(77)));
    }

    function test_Create_SameSaltReverts() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(42));
        factory.createCuratorVault(p, salt);
        // CREATE2 collision on identical (initcode, salt) ⇒ deploy reverts.
        vm.expectRevert();
        factory.createCuratorVault(p, salt);
    }

    // ================================================================
    // Full-args event
    // ================================================================

    function test_Create_EmitsFullArgsEvent() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(99));
        address predicted = factory.predictCuratorVault(p, salt);

        vm.expectEmit(true, true, true, true, address(factory));
        emit CuratorVaultCreated(predicted, CREATOR, salt, p);

        vm.prank(CREATOR);
        factory.createCuratorVault(p, salt);
    }
}
