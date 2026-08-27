// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {VenueVaultFactory} from "../contracts/VenueVaultFactory.sol";
import {VenueVault} from "../contracts/vaults/VenueVault.sol";

/// @dev Minimal mintable ERC20 — CDT / deposit-asset stand-in.
contract MockToken is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @title VenueVaultFactoryTest
/// @notice Creation, recognition mapping, CREATE2 salt determinism, and the
///         full-args event for the constructor-based curator-vault factory.
contract VenueVaultFactoryTest is Test {
    VenueVaultFactory internal factory;
    MockToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant REGISTRY = address(0x5E6157);
    address internal constant REVDIST = address(0xDDDD);
    address internal constant DRAW = address(0xD4A9);
    address internal constant CREATOR = address(0xC7EA704);

    event VenueVaultCreated(
        address indexed vault,
        address indexed creator,
        bytes32 indexed salt,
        VenueVault.CoreParams params
    );

    function setUp() public {
        factory = new VenueVaultFactory();
        cdt = new MockToken("CDT", "CDT");
    }

    /// @dev A valid CDT-instance CoreParams (asset == cdt ⇒ drawTracker may be
    ///      zero; here we still pass a non-zero one for realism).
    function _params() internal view returns (VenueVault.CoreParams memory p) {
        p = VenueVault.CoreParams({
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
        VenueVault.CoreParams memory p = _params();
        vm.prank(CREATOR);
        address vault = factory.createVenueVault(p, bytes32(uint256(1)));

        assertTrue(vault != address(0));
        assertTrue(factory.isVenueVault(vault));
        // isFactoryVault alias — the CuratorRegistry.IFactoryView gate.
        assertTrue(factory.isFactoryVault(vault));
        assertEq(factory.allVaultsLength(), 1);
        assertEq(factory.allVaults(0), vault);

        // Constructor wiring landed as immutables (byte-identical template).
        VenueVault cv = VenueVault(vault);
        assertEq(cv.owner(), OWNER);
        assertEq(cv.asset(), address(cdt));
        assertEq(address(cv.registry()), REGISTRY);
        assertEq(cv.revenueDistributor(), REVDIST);
        assertEq(cv.timelock(), 1 days);
        assertEq(cv.bufferTargetWad(), 1e17);
    }

    function test_Recognition_UnknownAddressNotRecognized() public view {
        assertFalse(factory.isVenueVault(address(0xBEEF)));
        assertFalse(factory.isFactoryVault(address(0xBEEF)));
    }

    function test_Create_TwoDistinctSaltsTwoVaults() public {
        address v1 = factory.createVenueVault(_params(), bytes32(uint256(1)));
        address v2 = factory.createVenueVault(_params(), bytes32(uint256(2)));
        assertTrue(v1 != v2);
        assertTrue(factory.isVenueVault(v1));
        assertTrue(factory.isVenueVault(v2));
        assertEq(factory.allVaultsLength(), 2);
    }

    // ================================================================
    // CREATE2 salt determinism
    // ================================================================

    function test_Predict_MatchesDeployedAddress() public {
        VenueVault.CoreParams memory p = _params();
        bytes32 salt = keccak256("deterministic");
        address predicted = factory.predictVenueVault(p, salt);

        address actual = factory.createVenueVault(p, salt);
        assertEq(actual, predicted);
    }

    function test_Predict_SaltChangesAddress() public view {
        VenueVault.CoreParams memory p = _params();
        address a = factory.predictVenueVault(p, bytes32(uint256(7)));
        address b = factory.predictVenueVault(p, bytes32(uint256(8)));
        assertTrue(a != b);
    }

    function test_Create_SameSaltReverts() public {
        VenueVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(42));
        factory.createVenueVault(p, salt);
        // CREATE2 collision on identical (initcode, salt) ⇒ deploy reverts.
        vm.expectRevert();
        factory.createVenueVault(p, salt);
    }

    // ================================================================
    // Full-args event
    // ================================================================

    function test_Create_EmitsFullArgsEvent() public {
        VenueVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(99));
        address predicted = factory.predictVenueVault(p, salt);

        vm.expectEmit(true, true, true, true, address(factory));
        emit VenueVaultCreated(predicted, CREATOR, salt, p);

        vm.prank(CREATOR);
        factory.createVenueVault(p, salt);
    }
}
