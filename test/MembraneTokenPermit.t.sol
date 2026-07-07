// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @title  MembraneTokenPermit tests
/// @notice Exercises the PORT-ONLY ERC-2612 permit surface added to
///         MembraneToken (W3). Covers the sign→transferFrom happy path plus
///         the four canonical failure modes (expired, wrong signer, nonce
///         replay) and DOMAIN_SEPARATOR sanity.
/// @dev    Fixture style mirrors test/Tokenfactory.t.sol: a MembraneToken
///         minted via a role-granted minter, prank-based actors. Here the
///         token itself acts as minter for brevity (ADMIN grants itself).
contract MembraneTokenPermitTest is Test {
    MembraneToken internal cdt;

    // Owner is derived from a known private key so vm.sign can produce a
    // valid ERC-2612 signature over the EIP-712 typed permit struct.
    uint256 internal constant OWNER_PK = 0xA11CE;
    uint256 internal constant WRONG_PK = 0xBAD;
    address internal owner;

    address internal constant ADMIN = address(0xD00D);
    address internal constant SPENDER = address(0x5EEDE);
    address internal constant SINK = address(0x51F5);

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    function setUp() public {
        owner = vm.addr(OWNER_PK);
        cdt = new MembraneToken("Membrane CDT", "CDT", ADMIN);
        // ADMIN grants itself MINTER_ROLE and mints the owner a balance.
        vm.startPrank(ADMIN);
        cdt.grantRole(cdt.MINTER_ROLE(), ADMIN);
        cdt.mint(owner, 1_000 ether);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Builds the EIP-712 digest for a permit and signs it with `pk`.
    function _signPermit(uint256 pk, address _owner, address spender, uint256 value, uint256 nonce, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, _owner, spender, value, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", cdt.DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(pk, digest);
    }

    // ---------------------------------------------------------------
    // Happy path
    // ---------------------------------------------------------------

    function test_Permit_HappyPath_SetsAllowanceAndSpends() public {
        uint256 value = 400 ether;
        uint256 deadline = block.timestamp + 1 hours;
        uint256 nonce = cdt.nonces(owner);

        (uint8 v, bytes32 r, bytes32 s) = _signPermit(OWNER_PK, owner, SPENDER, value, nonce, deadline);

        // Anyone may relay the permit; the owner never sends a tx.
        cdt.permit(owner, SPENDER, value, deadline, v, r, s);

        assertEq(cdt.allowance(owner, SPENDER), value, "allowance set by permit");
        assertEq(cdt.nonces(owner), nonce + 1, "nonce incremented");

        // Spend via transferFrom using the permit-granted allowance.
        vm.prank(SPENDER);
        cdt.transferFrom(owner, SINK, value);

        assertEq(cdt.balanceOf(SINK), value, "spender moved funds");
        assertEq(cdt.balanceOf(owner), 1_000 ether - value, "owner debited");
        assertEq(cdt.allowance(owner, SPENDER), 0, "allowance consumed");
    }

    // ---------------------------------------------------------------
    // Failure modes
    // ---------------------------------------------------------------

    function test_Permit_ExpiredDeadline_Reverts() public {
        uint256 value = 100 ether;
        // Deadline in the past.
        uint256 deadline = block.timestamp == 0 ? 0 : block.timestamp - 1;
        uint256 nonce = cdt.nonces(owner);

        (uint8 v, bytes32 r, bytes32 s) = _signPermit(OWNER_PK, owner, SPENDER, value, nonce, deadline);

        vm.expectRevert(abi.encodeWithSignature("ERC2612ExpiredSignature(uint256)", deadline));
        cdt.permit(owner, SPENDER, value, deadline, v, r, s);
    }

    function test_Permit_WrongSigner_Reverts() public {
        uint256 value = 100 ether;
        uint256 deadline = block.timestamp + 1 hours;
        uint256 nonce = cdt.nonces(owner);

        // Signed by the wrong key: recovered signer != owner.
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(WRONG_PK, owner, SPENDER, value, nonce, deadline);
        address recovered = vm.addr(WRONG_PK);

        vm.expectRevert(abi.encodeWithSignature("ERC2612InvalidSigner(address,address)", recovered, owner));
        cdt.permit(owner, SPENDER, value, deadline, v, r, s);
    }

    function test_Permit_NonceReplay_Reverts() public {
        uint256 value = 100 ether;
        uint256 deadline = block.timestamp + 1 hours;
        uint256 nonce = cdt.nonces(owner);

        (uint8 v, bytes32 r, bytes32 s) = _signPermit(OWNER_PK, owner, SPENDER, value, nonce, deadline);

        // First use succeeds and burns the nonce.
        cdt.permit(owner, SPENDER, value, deadline, v, r, s);
        assertEq(cdt.nonces(owner), nonce + 1, "nonce advanced after first use");

        // Replaying the same signature now hashes against nonce+1, so the
        // recovered signer no longer matches `owner`. Recompute what the
        // contract will recover (deterministic) to assert the exact error.
        bytes32 replayStruct = keccak256(abi.encode(PERMIT_TYPEHASH, owner, SPENDER, value, nonce + 1, deadline));
        bytes32 replayDigest = keccak256(abi.encodePacked("\x19\x01", cdt.DOMAIN_SEPARATOR(), replayStruct));
        address recovered = ECDSA.recover(replayDigest, v, r, s);
        assertTrue(recovered != owner, "replay recovers a different signer");

        vm.expectRevert(abi.encodeWithSignature("ERC2612InvalidSigner(address,address)", recovered, owner));
        cdt.permit(owner, SPENDER, value, deadline, v, r, s);
    }

    // ---------------------------------------------------------------
    // DOMAIN_SEPARATOR sanity
    // ---------------------------------------------------------------

    function test_DomainSeparator_MatchesEip712() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("Membrane CDT")),
                keccak256(bytes("1")),
                block.chainid,
                address(cdt)
            )
        );
        assertEq(cdt.DOMAIN_SEPARATOR(), expected, "DOMAIN_SEPARATOR matches EIP-712 domain");
    }

    function test_InitialNonceIsZero() public view {
        assertEq(cdt.nonces(owner), 0, "fresh account starts at nonce 0");
    }
}
