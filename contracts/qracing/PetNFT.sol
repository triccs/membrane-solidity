// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @title PetNFT — the "Membrane Pet" ERC-721 minted by the Q-Racing mint bridge.
/// @notice Pets are lazily minted from EIP-712 vouchers via MintClaim. Only a
///         single settable `minter` may mint; the deployer (owner) sets it once
///         to MintClaim. tokenIds auto-increment from 1 (id 0 is a "no pet"
///         sentinel). Each token records the `attrsHash` snapshotted at mint,
///         binding the on-chain pet to its off-chain attribute set.
contract PetNFT is ERC721, Ownable {
    using Strings for uint256;

    /// The sole address permitted to mint (set once to MintClaim by the owner).
    address public minter;

    /// Last-assigned id; also the total ever minted since ids are sequential.
    uint256 public totalMinted;

    /// Per-token attribute hash, snapshotted at mint from the voucher.
    mapping(uint256 => bytes32) public attrsHash;

    /// Metadata base; tokenURI is `baseURI` + decimal id.
    string public baseURI;

    event MinterSet(address indexed minter);
    event BaseURISet(string baseURI);
    event PetMinted(address indexed to, uint256 indexed tokenId, bytes32 attrsHash);

    error NotMinter();

    constructor(address initialOwner, string memory baseURI_)
        ERC721("Membrane Pet", "MPET")
        Ownable(initialOwner)
    {
        baseURI = baseURI_;
    }

    /// @notice Owner sets the minter (MintClaim). Callable again if it must be rotated.
    function setMinter(address minter_) external onlyOwner {
        minter = minter_;
        emit MinterSet(minter_);
    }

    /// @notice Owner updates the metadata base URI.
    function setBaseURI(string calldata baseURI_) external onlyOwner {
        baseURI = baseURI_;
        emit BaseURISet(baseURI_);
    }

    /// @notice Mint the next sequential tokenId to `to`, recording `attrsHash_`.
    /// @return id The freshly-minted tokenId.
    function mint(address to, bytes32 attrsHash_) external returns (uint256 id) {
        if (msg.sender != minter) revert NotMinter();
        unchecked {
            id = ++totalMinted;
        }
        attrsHash[id] = attrsHash_;
        _safeMint(to, id);
        emit PetMinted(to, id, attrsHash_);
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        return bytes(baseURI).length == 0 ? "" : string.concat(baseURI, tokenId.toString());
    }

    function _baseURI() internal view override returns (string memory) {
        return baseURI;
    }
}
