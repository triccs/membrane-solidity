// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {KeeperScheduledWorkBindingPropertyBase} from "../test/KeeperScheduledWorkBindingProperties.t.sol";

/// @notice Bounded actual-library symbolic entrypoint candidates. NOT RUN at authoring.
/// @dev Uses the same seven property bodies as the explicit Foundry fuzz twins.
/// Real factory, child, AsyncExitLedger and WorkRootLedger; only external boundaries doubled.
/// See base header for domain, trusted producer/controller assumptions and hash abstraction limits.
/// ChangedCommitment explicitly assumes digest difference, never keccak injectivity.
/// No claim of full venue authentication, production wiring, solver completion or formal closure.
/// Parent must set FOUNDRY_TEST=halmos and isolated FOUNDRY_OUT/FOUNDRY_CACHE_PATH,
/// then pass that output path through --forge-build-out. Installed Halmos always invokes
/// forge build, so serialize it behind the active parent build. Use explicit --solver-command
/// pointing to the local z3 binary to avoid automatic solver resolution/download.
contract KeeperScheduledWorkBindingSymbolic is KeeperScheduledWorkBindingPropertyBase {
    function check_AdmissionReplay(bytes32 id, uint96 shares, uint96 basis) public {
        _admissionReplay(id, shares, basis);
    }

    function check_ChangedCommitment(bytes32 id, uint96 shares, uint96 basis, uint96 changed, uint96 changedBasis)
        public
    {
        _changedCommitment(id, shares, basis, changed, changedBasis);
    }

    function check_UnknownCalls(bytes32 id) public {
        _unknownCalls(id);
    }

    function check_CommittedCalls(bytes32 id, uint64 shares, uint96 basis) public {
        _committedCalls(id, shares, basis);
    }

    function check_StartedCalls(bytes32 id, uint64 shares, uint96 basis) public {
        _startedCalls(id, shares, basis);
    }

    function check_ExecutedHistory(bytes32 id, uint64 shares, uint96 basis, address executor, address observer) public {
        _executedHistory(id, shares, basis, executor, observer);
    }

    function check_ObservedHistory(bytes32 id, uint64 shares, uint96 basis, address outsider, bool viaFinalize) public {
        _observedHistory(id, shares, basis, outsider, viaFinalize);
    }
}
