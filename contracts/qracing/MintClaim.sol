// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import {ByteToken} from "./ByteToken.sol";
import {PetNFT} from "./PetNFT.sol";

/// @title MintClaim — the Q-Racing lazy-mint bridge.
/// @notice Redeems an EIP-712 voucher signed by the trusted backend `signer`.
///         One transaction pulls the CDT mint fee, optionally mints a pet, and
///         optionally mints BYTE — all to `msg.sender`. Nonces are single-use,
///         so a voucher can never be replayed.
/// @dev    Fee is paid in CDT (an ERC-20), NOT the native token: the frontend
///         swaps any user asset (USDC/ETH) to CDT before the call, so the
///         contract only ever sees CDT. `claim` is therefore non-payable.
contract MintClaim is EIP712, Ownable {
    using SafeERC20 for IERC20;

    /// EIP-712 typed voucher. Field order is load-bearing — the backend signer
    /// and the frontend must mirror it exactly.
    struct Voucher {
        address to; // recipient; must equal msg.sender at claim time
        bytes32 petAttrsHash; // pet attributes; bytes32(0) => BYTE-only claim, no pet
        uint256 byteAmount; // BYTE to mint; 0 => no BYTE
        uint256 nonce; // single-use replay guard
        uint256 deadline; // unix seconds; claim reverts after this
    }

    bytes32 public constant VOUCHER_TYPEHASH = keccak256(
        "Voucher(address to,bytes32 petAttrsHash,uint256 byteAmount,uint256 nonce,uint256 deadline)"
    );

    ByteToken public immutable byteToken;
    PetNFT public immutable petNFT;
    IERC20 public immutable cdt;

    /// Trusted backend voucher signer.
    address public signer;
    /// CDT fee charged per claim, in CDT base units.
    uint256 public mintFee;
    /// Where collected CDT fees are forwarded.
    address public feeRecipient;

    mapping(uint256 => bool) public nonceUsed;

    event Claimed(address indexed to, uint256 tokenId, uint256 byteAmount, uint256 nonce);
    event SignerSet(address indexed signer);
    event MintFeeSet(uint256 mintFee);
    event FeeRecipientSet(address indexed feeRecipient);

    error DeadlineExpired();
    error WrongRecipient();
    error BadSignature();
    error NonceUsed();
    error ZeroAddress();

    constructor(
        address initialOwner,
        ByteToken byteToken_,
        PetNFT petNFT_,
        IERC20 cdt_,
        address signer_,
        uint256 mintFee_,
        address feeRecipient_
    ) EIP712("MembraneQRacing", "1") Ownable(initialOwner) {
        if (
            address(byteToken_) == address(0) || address(petNFT_) == address(0)
                || address(cdt_) == address(0) || signer_ == address(0) || feeRecipient_ == address(0)
        ) revert ZeroAddress();
        byteToken = byteToken_;
        petNFT = petNFT_;
        cdt = cdt_;
        signer = signer_;
        mintFee = mintFee_;
        feeRecipient = feeRecipient_;
    }

    /// @notice Redeem a voucher: pay the CDT fee, mint pet and/or BYTE to the caller.
    /// @param v   The signed voucher. `v.to` must equal `msg.sender`.
    /// @param sig The backend `signer`'s EIP-712 signature over `v`.
    function claim(Voucher calldata v, bytes calldata sig) external {
        if (block.timestamp > v.deadline) revert DeadlineExpired();
        if (v.to != msg.sender) revert WrongRecipient();
        if (nonceUsed[v.nonce]) revert NonceUsed();

        bytes32 digest = _hashTypedDataV4(
            keccak256(abi.encode(VOUCHER_TYPEHASH, v.to, v.petAttrsHash, v.byteAmount, v.nonce, v.deadline))
        );
        if (ECDSA.recover(digest, sig) != signer) revert BadSignature();

        nonceUsed[v.nonce] = true;

        // Pull the CDT fee straight to the recipient (fee may be zero).
        if (mintFee != 0) cdt.safeTransferFrom(msg.sender, feeRecipient, mintFee);

        uint256 tokenId;
        if (v.petAttrsHash != bytes32(0)) {
            tokenId = petNFT.mint(msg.sender, v.petAttrsHash);
        }
        if (v.byteAmount != 0) {
            byteToken.mint(msg.sender, v.byteAmount);
        }

        emit Claimed(v.to, tokenId, v.byteAmount, v.nonce);
    }

    // ----- Owner configuration -----

    function setSigner(address signer_) external onlyOwner {
        if (signer_ == address(0)) revert ZeroAddress();
        signer = signer_;
        emit SignerSet(signer_);
    }

    function setMintFee(uint256 mintFee_) external onlyOwner {
        mintFee = mintFee_;
        emit MintFeeSet(mintFee_);
    }

    function setFeeRecipient(address feeRecipient_) external onlyOwner {
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        feeRecipient = feeRecipient_;
        emit FeeRecipientSet(feeRecipient_);
    }

    /// @notice The EIP-712 domain separator, exposed for backend/frontend mirroring.
    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }
}
