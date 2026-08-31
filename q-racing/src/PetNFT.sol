// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title PetNFT — pets are ERC-721s; a wallet owns a stable of them.
/// @notice Minimal, hand-rolled ERC-721 (same philosophy as Bytes.sol: no OZ
///         inheritance, just the surface the game needs). The tokenId IS the
///         pet's identity — every pet's brain (QRaceEngine Q-table), health
///         record, trophies and consumables key off this id in PocketGP, so
///         transferring the token transfers the whole runner with it.
///
///         Minting is gated exactly like Bytes: the game contract is the root
///         authority and the only party that can grant additional minters.
///         There is no owner mint, no burn, no pause. tokenIds start at 1, so
///         id 0 is a safe "no pet" sentinel throughout PocketGP.
contract PetNFT {
    string public constant name = "Maze Runners";
    string public constant symbol = "RUNNER";

    /// Total ever minted; also the last-assigned id since ids are sequential.
    uint256 public totalMinted;

    mapping(uint256 => address) internal _owners;
    mapping(address => uint256) internal _balances;
    mapping(uint256 => address) internal _tokenApprovals;
    mapping(address => mapping(address => bool)) internal _operatorApprovals;

    address public immutable game;
    /// Additional contracts allowed to mint (parity with Bytes' minter set).
    mapping(address => bool) public minters;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);

    error NotGame();
    error NotMinted();
    error NotAuthorized();
    error ZeroAddress();

    constructor(address game_) { game = game_; }

    modifier onlyMinter() { if (msg.sender != game && !minters[msg.sender]) revert NotGame(); _; }

    function setMinter(address m, bool ok) external {
        if (msg.sender != game) revert NotGame();
        minters[m] = ok;
    }

    /// Mint the next sequential tokenId to `to`. Game/minter only.
    function mint(address to) external onlyMinter returns (uint256 id) {
        if (to == address(0)) revert ZeroAddress();
        unchecked { id = ++totalMinted; }
        _owners[id] = to;
        unchecked { _balances[to] += 1; }
        emit Transfer(address(0), to, id);
    }

    function balanceOf(address who) external view returns (uint256) {
        if (who == address(0)) revert ZeroAddress();
        return _balances[who];
    }

    function ownerOf(uint256 tokenId) public view returns (address o) {
        o = _owners[tokenId];
        if (o == address(0)) revert NotMinted();
    }

    function getApproved(uint256 tokenId) external view returns (address) {
        if (_owners[tokenId] == address(0)) revert NotMinted();
        return _tokenApprovals[tokenId];
    }

    function isApprovedForAll(address o, address operator) external view returns (bool) {
        return _operatorApprovals[o][operator];
    }

    function approve(address to, uint256 tokenId) external {
        address o = ownerOf(tokenId);
        if (msg.sender != o && !_operatorApprovals[o][msg.sender]) revert NotAuthorized();
        _tokenApprovals[tokenId] = to;
        emit Approval(o, to, tokenId);
    }

    function setApprovalForAll(address operator, bool approved) external {
        _operatorApprovals[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    function transferFrom(address from, address to, uint256 tokenId) public {
        if (to == address(0)) revert ZeroAddress();
        address o = ownerOf(tokenId);
        if (o != from) revert NotAuthorized();
        if (
            msg.sender != o &&
            msg.sender != _tokenApprovals[tokenId] &&
            !_operatorApprovals[o][msg.sender]
        ) revert NotAuthorized();

        delete _tokenApprovals[tokenId];
        unchecked { _balances[from] -= 1; _balances[to] += 1; }
        _owners[tokenId] = to;
        emit Transfer(from, to, tokenId);
    }

    /// Safe transfer with receiver acknowledgement, for marketplace compat.
    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        safeTransferFrom(from, to, tokenId, "");
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes memory data) public {
        transferFrom(from, to, tokenId);
        if (to.code.length != 0) {
            try IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data) returns (bytes4 ret) {
                if (ret != IERC721Receiver.onERC721Received.selector) revert NotAuthorized();
            } catch {
                revert NotAuthorized();
            }
        }
    }

    /// Empty for now — metadata lands in a later stage.
    function tokenURI(uint256 tokenId) external view returns (string memory) {
        if (_owners[tokenId] == address(0)) revert NotMinted();
        return "";
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return
            interfaceId == 0x01ffc9a7 || // ERC165
            interfaceId == 0x80ac58cd || // ERC721
            interfaceId == 0x5b5e139f;   // ERC721Metadata
    }
}

interface IERC721Receiver {
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata data)
        external returns (bytes4);
}
