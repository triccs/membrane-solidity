// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {ByteToken} from "../contracts/qracing/ByteToken.sol";
import {PetNFT} from "../contracts/qracing/PetNFT.sol";
import {MintClaim} from "../contracts/qracing/MintClaim.sol";
import {
    MockERC20,
    WETH9,
    MinimalV2Factory,
    MinimalV2Pair,
    MinimalV2Router02
} from "../contracts/qracing/mocks/MinimalV2Dex.sol";

/// @title DeployQRacingMint — anvil deploy for the Q-Racing mint bridge.
/// @notice Deploys ByteToken, PetNFT, and MintClaim, wires the mint authorities
///         and the trusted signer, and (on anvil) stands up a mock CDT with a
///         funded test user so `claim` can be exercised end-to-end.
/// @dev    ANVIL ONLY. Env:
///           PRIVATE_KEY     deployer/owner key
///           MINT_SIGNER     trusted backend voucher signer address
///           FEE_RECIPIENT   where CDT fees are forwarded (defaults to owner)
///           MINT_FEE        CDT fee in base units (defaults to 25e18)
///           CDT_ADDRESS     existing CDT; if unset a mock CDT is deployed
///           TEST_USER       address funded with mock CDT (optional)
contract DeployQRacingMint is Script {
    function run() external {
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        address owner = pk != 0 ? vm.addr(pk) : msg.sender;
        address signer = vm.envAddress("MINT_SIGNER");
        address feeRecipient = vm.envOr("FEE_RECIPIENT", owner);
        uint256 mintFee = vm.envOr("MINT_FEE", uint256(25e18));
        string memory baseURI = vm.envOr("PET_BASE_URI", string("https://api.membrane.fi/pet/"));
        address cdtAddr = vm.envOr("CDT_ADDRESS", address(0));

        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast();
        }

        // CDT: reuse a canonical deployment if provided, else stand up a mock.
        MembraneToken cdt;
        if (cdtAddr == address(0)) {
            cdt = new MembraneToken("Membrane CDT", "CDT", owner);
            cdt.grantRole(cdt.MINTER_ROLE(), owner);
            address testUser = vm.envOr("TEST_USER", address(0));
            if (testUser != address(0)) {
                cdt.mint(testUser, 1_000e18);
            }
        } else {
            cdt = MembraneToken(cdtAddr);
        }

        ByteToken byteToken = new ByteToken(owner);
        PetNFT petNFT = new PetNFT(owner, baseURI);
        MintClaim mintClaim =
            new MintClaim(owner, byteToken, petNFT, IERC20(address(cdt)), signer, mintFee, feeRecipient);

        // Wire mint authorities to the bridge.
        byteToken.setMinter(address(mintClaim));
        petNFT.setMinter(address(mintClaim));

        // --- Local swap venue (ANVIL ONLY) ---------------------------------
        // The frontend lets users pay the CDT fee in USDC/ETH, swapping to CDT
        // before `claim`. Stand up a minimal V2 DEX with seeded CDT/USDC and
        // CDT/WETH pools so those quotes and swaps resolve on anvil.
        WETH9 weth = new WETH9();
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MinimalV2Factory factory = new MinimalV2Factory();
        MinimalV2Router02 router = new MinimalV2Router02(address(factory), address(weth));

        // CDT/USDC: 1,000,000 CDT (18dp) : 1,000,000 USDC (6dp) => ~$1.
        address cdtUsdcPair = factory.createPair(address(cdt), address(usdc));
        cdt.mint(cdtUsdcPair, 1_000_000e18);
        usdc.mint(cdtUsdcPair, 1_000_000e6);
        MinimalV2Pair(cdtUsdcPair).mint(owner);

        // CDT/WETH: 1,000,000 CDT : 250 WETH.
        address cdtWethPair = factory.createPair(address(cdt), address(weth));
        cdt.mint(cdtWethPair, 1_000_000e18);
        weth.deposit{value: 250 ether}();
        weth.transfer(cdtWethPair, 250 ether);
        MinimalV2Pair(cdtWethPair).mint(owner);

        vm.stopBroadcast();

        console2.log("== Q-Racing Mint Bridge ==");
        console2.log("owner        :", owner);
        console2.log("signer       :", signer);
        console2.log("feeRecipient :", feeRecipient);
        console2.log("mintFee (CDT):", mintFee);
        console2.log("CDT          :", address(cdt));
        console2.log("ByteToken    :", address(byteToken));
        console2.log("PetNFT       :", address(petNFT));
        console2.log("MintClaim    :", address(mintClaim));
        console2.log("== Local Swap Venue (Uniswap V2-style, anvil only) ==");
        console2.log("factory      :", address(factory));
        console2.log("router02     :", address(router));
        console2.log("WETH9        :", address(weth));
        console2.log("USDC (6dp)   :", address(usdc));
        console2.log("pair CDT/USDC:", cdtUsdcPair);
        console2.log("pair CDT/WETH:", cdtWethPair);
    }
}
