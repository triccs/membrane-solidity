// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {ByteToken} from "../contracts/qracing/ByteToken.sol";
import {PetNFT} from "../contracts/qracing/PetNFT.sol";
import {MintClaim} from "../contracts/qracing/MintClaim.sol";

/// @title QRacingMintTest — bridge coverage for the Q-Racing lazy-mint path.
contract QRacingMintTest is Test {
    ByteToken internal byteToken;
    PetNFT internal petNFT;
    MembraneToken internal cdt;
    MintClaim internal mintClaim;

    address internal owner = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);
    address internal user;
    uint256 internal userKey = 0xBEEF;

    // Trusted backend signer.
    address internal signer;
    uint256 internal signerKey = 0x5161;

    // Rogue signer for the negative case.
    uint256 internal rogueKey = 0xBAD;

    uint256 internal constant FEE = 25e18; // 25 CDT
    bytes32 internal constant ATTRS = keccak256("pet-attrs");

    bytes32 internal constant VOUCHER_TYPEHASH = keccak256(
        "Voucher(address to,bytes32 petAttrsHash,uint256 byteAmount,uint256 nonce,uint256 deadline)"
    );

    function setUp() public {
        user = vm.addr(userKey);
        signer = vm.addr(signerKey);

        vm.startPrank(owner);
        byteToken = new ByteToken(owner);
        petNFT = new PetNFT(owner, "https://api.membrane.fi/pet/");
        cdt = new MembraneToken("Membrane CDT", "CDT", owner);
        mintClaim = new MintClaim(owner, byteToken, petNFT, IERC20(address(cdt)), signer, FEE, feeRecipient);

        // Wire the mint authorities to the bridge.
        byteToken.setMinter(address(mintClaim));
        petNFT.setMinter(address(mintClaim));

        // Fund the user with CDT and have them approve the bridge.
        cdt.grantRole(cdt.MINTER_ROLE(), owner);
        cdt.mint(user, 1_000e18);
        vm.stopPrank();

        vm.prank(user);
        cdt.approve(address(mintClaim), type(uint256).max);
    }

    // ----- helpers -----

    function _voucher(bytes32 attrs, uint256 byteAmount, uint256 nonce, uint256 deadline)
        internal
        view
        returns (MintClaim.Voucher memory v)
    {
        v = MintClaim.Voucher({to: user, petAttrsHash: attrs, byteAmount: byteAmount, nonce: nonce, deadline: deadline});
    }

    function _digest(MintClaim.Voucher memory v) internal view returns (bytes32) {
        bytes32 structHash =
            keccak256(abi.encode(VOUCHER_TYPEHASH, v.to, v.petAttrsHash, v.byteAmount, v.nonce, v.deadline));
        return keccak256(abi.encodePacked("\x19\x01", mintClaim.domainSeparator(), structHash));
    }

    function _sign(uint256 key, MintClaim.Voucher memory v) internal view returns (bytes memory) {
        (uint8 vSig, bytes32 r, bytes32 s) = vm.sign(key, _digest(v));
        return abi.encodePacked(r, s, vSig);
    }

    // ----- tests -----

    function test_HappyPath_MintsPetAndByte() public {
        MintClaim.Voucher memory v = _voucher(ATTRS, 500e18, 1, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        mintClaim.claim(v, sig);

        assertEq(petNFT.ownerOf(1), user, "pet owner");
        assertEq(petNFT.attrsHash(1), ATTRS, "attrs stored");
        assertEq(petNFT.totalMinted(), 1, "one pet minted");
        assertEq(byteToken.balanceOf(user), 500e18, "byte minted");
        assertTrue(mintClaim.nonceUsed(1), "nonce consumed");
        assertEq(cdt.balanceOf(feeRecipient), FEE, "fee forwarded");
    }

    function test_ByteOnlyClaim_NoPet() public {
        MintClaim.Voucher memory v = _voucher(bytes32(0), 750e18, 7, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        mintClaim.claim(v, sig);

        assertEq(petNFT.totalMinted(), 0, "no pet minted");
        assertEq(byteToken.balanceOf(user), 750e18, "byte minted");
        assertEq(cdt.balanceOf(feeRecipient), FEE, "fee forwarded");
    }

    function test_WrongSigner_Reverts() public {
        MintClaim.Voucher memory v = _voucher(ATTRS, 1, 2, block.timestamp + 1 hours);
        bytes memory sig = _sign(rogueKey, v); // signed by a non-trusted key

        vm.prank(user);
        vm.expectRevert(MintClaim.BadSignature.selector);
        mintClaim.claim(v, sig);
    }

    function test_ReplayedNonce_Reverts() public {
        MintClaim.Voucher memory v = _voucher(ATTRS, 100e18, 3, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        mintClaim.claim(v, sig);

        vm.prank(user);
        vm.expectRevert(MintClaim.NonceUsed.selector);
        mintClaim.claim(v, sig);
    }

    function test_ExpiredDeadline_Reverts() public {
        vm.warp(1_000_000);
        MintClaim.Voucher memory v = _voucher(ATTRS, 1, 4, block.timestamp - 1);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        vm.expectRevert(MintClaim.DeadlineExpired.selector);
        mintClaim.claim(v, sig);
    }

    function test_WrongRecipient_Reverts() public {
        // Voucher is for `user`, but a different address submits it.
        MintClaim.Voucher memory v = _voucher(ATTRS, 1, 5, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        address stranger = address(0x5713);
        vm.prank(stranger);
        vm.expectRevert(MintClaim.WrongRecipient.selector);
        mintClaim.claim(v, sig);
    }

    function test_MissingAllowance_Reverts() public {
        // Revoke the CDT allowance the fee pull needs.
        vm.prank(user);
        cdt.approve(address(mintClaim), 0);

        MintClaim.Voucher memory v = _voucher(ATTRS, 1, 6, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        vm.expectRevert(); // SafeERC20 wraps the allowance failure
        mintClaim.claim(v, sig);
    }

    function test_InsufficientBalance_Reverts() public {
        // Drain the user's CDT so the fee pull cannot settle.
        uint256 bal = cdt.balanceOf(user);
        vm.prank(user);
        cdt.transfer(address(0xDEAD), bal);

        MintClaim.Voucher memory v = _voucher(ATTRS, 1, 8, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        vm.expectRevert(); // SafeERC20 wraps the balance failure
        mintClaim.claim(v, sig);
    }

    function test_FeeForwardedToRecipient() public {
        uint256 before = cdt.balanceOf(feeRecipient);
        MintClaim.Voucher memory v = _voucher(ATTRS, 0, 9, block.timestamp + 1 hours);
        bytes memory sig = _sign(signerKey, v);

        vm.prank(user);
        mintClaim.claim(v, sig);

        assertEq(cdt.balanceOf(feeRecipient) - before, FEE, "exactly the fee lands on recipient");
        assertEq(petNFT.ownerOf(1), user, "pet still minted with zero byteAmount");
    }
}
