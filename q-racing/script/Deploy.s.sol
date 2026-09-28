// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockCDT} from "../src/MockCDT.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {DeployStack} from "./DeployStack.sol";

/// Deploys the full Pocket GP stack to a LOCAL anvil (run.sh): the shared
/// DeployStack routine (identical to DeployMainnet) with a MockCDT and — unless
/// the USDC env var points at one — a MockUSDC (6 decimals), then funds the
/// deploying account with test CDT + USDC so the UI can hatch / bud / breed.
///
/// Rival training is deliberately NOT done here: it is thousands of on-chain
/// training races; folding it into one forge script means a single enormous
/// simulation+broadcast that gets killed part-way and leaves deployment.json
/// pointing at addresses with no code (vm.writeJson runs during simulation).
/// scripts/train-rivals.sh does it in small independent txs instead.
///
/// Env (all optional): USDC (an existing 6-dec token), REV_DISTRIBUTOR
/// (WorldRegistry's retained immutable; default deployer), MANIFEST (manifest
/// path; default ./ui/deployment.json — the file run.sh and the UI read).
contract Deploy is DeployStack {
    function run() external {
        address usdcEnv = vm.envOr("USDC", address(0));
        string memory manifest = vm.envOr("MANIFEST", string("./ui/deployment.json"));

        vm.startBroadcast();
        MockCDT cdt = new MockCDT();
        address usdcA = usdcEnv;
        if (usdcA == address(0)) usdcA = address(new MockUSDC());
        _deployStack(usdcA, address(cdt), vm.envOr("REV_DISTRIBUTOR", msg.sender));
        // local convenience: fund the deploying account so the UI can pay fees
        cdt.mint(msg.sender, 1000 ether);
        if (usdcEnv == address(0)) MockUSDC(usdcA).mint(msg.sender, 1_000_000e6);
        vm.stopBroadcast();

        _writeManifest(manifest);
    }
}
