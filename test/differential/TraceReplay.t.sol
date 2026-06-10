// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title TraceReplay
/// @notice Abstract base for differential tests that replay a Quint-generated
///         ITF (Informal Trace Format) trace against the Solidity port and
///         assert the post-state hash matches at every step.
/// @dev Quint produces ITF JSON via `quint run --mbt --out-itf=<path> ...`.
///      The format (https://apalache.informal.systems/docs/adr/015adr-trace.html)
///      is roughly:
///
///        {
///          "#meta": {...},
///          "vars":  ["v1", "v2", ...],
///          "states": [
///            { "#meta": {"index": 0}, "v1": ..., "v2": ..., "mbt::actionTaken": "Init", "mbt::nondetPicks": {...} },
///            { "#meta": {"index": 1}, "v1": ..., "v2": ..., "mbt::actionTaken": "Deposit", "mbt::nondetPicks": {...} },
///            ...
///          ]
///        }
///
///      Each state after the initial one represents the post-state of firing
///      `actionTaken` with the parameters captured under `mbt::nondetPicks`.
///      Subclasses implement `_applyAction` to dispatch to the equivalent
///      Solidity contract function and `_stateHash` to produce a deterministic
///      digest of the state vars the trace references.
abstract contract TraceReplay is Test {
    using stdJson for string;

    /// @dev Path to the ITF JSON, relative to the project root. Subclasses set
    ///      this in `setUp` before invoking `_replay`.
    string internal tracePath;

    /// @dev Cached raw JSON, loaded by `_replay`.
    string internal traceJson;

    // -------------------------------------------------------------------------
    // Hook surface implemented per organ
    // -------------------------------------------------------------------------

    /// @notice Dispatch a Quint action to the matching Solidity function.
    /// @param actionName The value of `mbt::actionTaken` for this transition.
    /// @param stateSelector A jq-style selector that resolves to the post-state
    ///                      object containing both `mbt::nondetPicks` and the
    ///                      full set of state vars. Subclasses use stdJson +
    ///                      `vm.parseJson*` to pull the fields they need.
    function _applyAction(string memory actionName, string memory stateSelector) internal virtual;

    /// @notice Compute a deterministic hash of the contract state under test.
    /// @dev Should cover every state variable referenced by the trace; out-of-
    ///      trace state can be ignored. Use `keccak256(abi.encode(...))`.
    function _stateHash() internal view virtual returns (bytes32);

    /// @notice Compute the expected post-state hash for the given trace state.
    /// @dev Subclasses parse out the relevant vars and hash them in the SAME
    ///      shape as `_stateHash` does on the contract side.
    /// @param stateSelector jq-style selector pointing at the trace state object.
    function _expectedStateHash(string memory stateSelector) internal view virtual returns (bytes32);

    /// @notice Initialize the contract under test from the trace's initial state.
    /// @dev Called once before the first transition. Subclasses deploy / wire
    ///      / seed the contract here. Default is a no-op.
    function _initFromState(string memory /*initStateSelector*/) internal virtual {}

    // -------------------------------------------------------------------------
    // Replay driver
    // -------------------------------------------------------------------------

    /// @notice Top-level entry point. Reads the trace, applies each transition,
    ///         and asserts the post-state hash matches at every step.
    function _replay() internal {
        require(bytes(tracePath).length > 0, "TraceReplay: tracePath unset");
        traceJson = vm.readFile(tracePath);

        // Pull the array of `mbt::actionTaken` values to learn the trace length
        // and the action sequence in one shot. The first entry is "Init"
        // (Quint's mbt convention), subsequent entries are the actions fired.
        string[] memory actions = vm.parseJsonStringArray(traceJson, ".states[*].\"mbt::actionTaken\"");
        require(actions.length >= 1, "TraceReplay: empty trace");

        // 1. Bootstrap from state[0].
        string memory initSel = ".states[0]";
        _initFromState(initSel);
        bytes32 expectedInit = _expectedStateHash(initSel);
        bytes32 actualInit = _stateHash();
        assertEq(actualInit, expectedInit, "init state hash mismatch");

        // 2. Walk transitions.
        for (uint256 i = 1; i < actions.length; i++) {
            string memory sel = string.concat(".states[", vm.toString(i), "]");
            _applyAction(actions[i], sel);

            bytes32 expected = _expectedStateHash(sel);
            bytes32 actual = _stateHash();
            assertEq(actual, expected, string.concat("step ", vm.toString(i), " state hash mismatch"));
        }
    }

    // -------------------------------------------------------------------------
    // JSON helpers (selector-rooted)
    // -------------------------------------------------------------------------

    function _readString(string memory selector) internal view returns (string memory) {
        return vm.parseJsonString(traceJson, selector);
    }

    function _readUint(string memory selector) internal view returns (uint256) {
        return vm.parseJsonUint(traceJson, selector);
    }

    function _readInt(string memory selector) internal view returns (int256) {
        return vm.parseJsonInt(traceJson, selector);
    }

    function _readBool(string memory selector) internal view returns (bool) {
        return vm.parseJsonBool(traceJson, selector);
    }

    function _readUintArray(string memory selector) internal view returns (uint256[] memory) {
        return vm.parseJsonUintArray(traceJson, selector);
    }

    function _readStringArray(string memory selector) internal view returns (string[] memory) {
        return vm.parseJsonStringArray(traceJson, selector);
    }

    /// @dev Read a Quint Addr (encoded as a bare string label in ITF) and
    ///      derive a deterministic Solidity address. Mirrors the convention
    ///      used in `test/invariants/*Invariants.t.sol`.
    function _readAddress(string memory selector) internal view returns (address) {
        return _addrOf(_readString(selector));
    }

    /// @dev Map a Quint Addr label to a Solidity address.
    function _addrOf(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }
}
