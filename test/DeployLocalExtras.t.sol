// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IMulticall3} from "forge-std/interfaces/IMulticall3.sol";
import {DeployLocalExtras} from "../script/DeployLocalExtras.s.sol";

/// @title  DeployLocalExtras tests (W5)
/// @notice Proves the DeployLocalExtras script installs a WORKING Multicall3 at
///         the canonical address and that the presence-guard is idempotent.
/// @dev    forge test starts with an empty canonical address (unlike a default
///         anvil node), so this exercises the real etch path end-to-end,
///         including a live aggregate3 batch call against the etched code.
contract DeployLocalExtrasTest is Test {
    address internal constant MULTICALL3 = 0xcA11bde05977b3631167028862bE2a173976CA11;

    DeployLocalExtras internal deployer;

    function setUp() public {
        deployer = new DeployLocalExtras();
    }

    function test_Etch_InstallsWorkingMulticall3() public {
        assertEq(MULTICALL3.code.length, 0, "canonical address empty before etch");

        bool etched = deployer.etchMulticall3();
        assertTrue(etched, "etch reported success");
        assertGt(MULTICALL3.code.length, 0, "runtime code present after etch");

        // Batch two view calls through aggregate3 to prove the etched code
        // dispatches correctly and decodes the way the frontend expects.
        IMulticall3.Call3[] memory calls = new IMulticall3.Call3[](2);
        calls[0] = IMulticall3.Call3({
            target: MULTICALL3,
            allowFailure: false,
            callData: abi.encodeWithSelector(IMulticall3.getBlockNumber.selector)
        });
        calls[1] = IMulticall3.Call3({
            target: MULTICALL3,
            allowFailure: false,
            callData: abi.encodeWithSelector(IMulticall3.getChainId.selector)
        });

        IMulticall3.Result[] memory results = IMulticall3(MULTICALL3).aggregate3(calls);

        assertEq(results.length, 2, "two results");
        assertTrue(results[0].success && results[1].success, "both sub-calls succeeded");
        assertEq(abi.decode(results[0].returnData, (uint256)), block.number, "getBlockNumber matches");
        assertEq(abi.decode(results[1].returnData, (uint256)), block.chainid, "getChainId matches");
    }

    function test_Etch_SkipsWhenAlreadyPresent() public {
        assertTrue(deployer.etchMulticall3(), "first etch installs");
        // Second invocation must be a no-op (idempotent guard).
        assertFalse(deployer.etchMulticall3(), "second etch is a no-op");
    }

    function test_Run_EntrypointEtches() public {
        assertEq(MULTICALL3.code.length, 0, "empty before run");
        deployer.run();
        assertGt(MULTICALL3.code.length, 0, "run() etched Multicall3");
    }
}
