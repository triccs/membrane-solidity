// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Bounded, ownerless observations of caller-selected asynchronous adapter ABIs.
/// @dev Decoder selection and self-reported bindings do not authenticate an adapter or admit it
///      to any protocol. READY means a trigger was observed; execution and payout can still fail.
///      CALLABLE means a candidate action exists but objective progress cannot be established here.
///      Actions are observational descriptors only; this dormant satellite emits no mutator calldata.
///      stateVersion is an observation fingerprint, not an executor-enforced nonce. There is no
///      custody, authorization, reward quote, reserve policy, source-yield attribution or wiring.
contract AsyncActiveWorkPreview {
    enum Phase {
        UNKNOWN,
        WAITING,
        CALLABLE,
        READY
    }
    enum Action {
        NONE,
        FINALIZE_EXIT,
        PROGRESS_EXIT,
        CLAIM_INTERMEDIATE,
        CONVERT_INTERMEDIATE,
        CHECKPOINT_EXIT,
        REKICK_EXIT
    }
    enum Reason {
        NONE,
        NO_ACTIVE_WORK,
        READ_FAILED,
        MALFORMED,
        RUNTIME_CHANGED,
        NATIVE_STATE_MISMATCH,
        NOT_MATURE,
        NO_OBJECTIVE_PROGRESS,
        CLAIMABILITY_UNAVAILABLE,
        PRIVATE_SNAPSHOT_UNAVAILABLE
    }

    struct Result {
        uint8 decoderFamily;
        Phase phase;
        Reason reason;
        address target;
        uint256 ticketId;
        bytes32 workKey;
        bytes32 stateVersion;
        uint256 notBefore;
        Action action;
        uint256 actionAmount;
        bool yieldEstimateAvailable;
        uint256 grossYieldEstimate;
    }

    struct Observation {
        Reason error;
        bytes32 digest;
        address adapter;
        address venue;
        address terminalAsset;
        address intermediateAsset;
        address controller;
        address ledger;
        bytes32 externalKey;
        uint256 ticketCapabilities;
        uint256 ticketStaleAt;
        uint256 ticketAttempts;
    }

    uint256 private constant READ_GAS = 30_000;
    // ticket() reads a 23-word struct from up to 19 cold storage slots. This distinct fixed
    // budget is proposed for cold-state verification; all scalar/native reads retain 30,000.
    uint256 private constant TICKET_READ_GAS = 75_000;
    bytes32 private constant VERSION_DOMAIN = keccak256("membrane.async-active-work-preview.observation.v1");

    function previewScheduled(address adapter) external view returns (Result memory) {
        return _preview(adapter, 1);
    }

    function previewStreaming(address adapter) external view returns (Result memory) {
        return _preview(adapter, 2);
    }

    function previewCancellable(address adapter) external view returns (Result memory) {
        return _preview(adapter, 3);
    }

    function previewIntermediate(address adapter) external view returns (Result memory) {
        return _preview(adapter, 4);
    }

    function previewPush(address adapter) external view returns (Result memory) {
        return _preview(adapter, 5);
    }

    function previewAuction(address adapter) external view returns (Result memory) {
        return _preview(adapter, 6);
    }

    function _preview(address adapter, uint8 family) private view returns (Result memory r) {
        r.decoderFamily = family;
        r.target = adapter;
        Observation memory o;
        o.adapter = adapter;
        o.digest =
            keccak256(abi.encode(VERSION_DOMAIN, block.chainid, address(this), family, adapter, adapter.codehash));
        if (adapter.code.length == 0) return _unknown(r, Reason.READ_FAILED);
        r.ticketId = _get(o, adapter, "activeTicketId()");
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (r.ticketId == 0) {
            r.phase = Phase.WAITING;
            r.reason = Reason.NO_ACTIVE_WORK;
            return _finish(o, r, false);
        }
        _bindings(o, r.ticketId, family);
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (family == 6) {
            r.workKey = bytes32(_get(o, adapter, "activeAttemptId()"));
        } else if (family == 5) {
            r.workKey = o.externalKey;
        } else {
            r.workKey = bytes32(_get(o, adapter, "activeExternalKey()"));
            if (r.workKey != o.externalKey) o.error = Reason.NATIVE_STATE_MISMATCH;
        }
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (r.workKey == bytes32(0)) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        if (family == 1) return _scheduled(o, r);
        if (family == 2 || family == 3) return _pull(o, r, family == 3);
        if (family == 4) return _intermediate(o, r);
        if (family == 5) return _push(o, r);
        return _auction(o, r);
    }

    function _bindings(Observation memory o, uint256 ticketId, uint8 family) private view {
        o.venue = _address(o, o.adapter, "venue()");
        o.terminalAsset = _address(o, o.adapter, "terminalAsset()");
        o.intermediateAsset = _address(o, o.adapter, "intermediateAsset()");
        o.controller = _address(o, o.adapter, "controller()");
        o.ledger = _address(o, o.adapter, "asyncExitLedger()");
        address bridge = _address(o, o.adapter, "bridgeAsset()");
        uint256 capabilities = _get(o, o.adapter, "capabilities()");
        bytes32 expected = bytes32(_get(o, o.adapter, "venueRuntimeCodehash()"));
        if (o.error != Reason.NONE) return;
        if (capabilities > type(uint8).max) {
            o.error = Reason.MALFORMED;
            return;
        }
        if (
            o.venue.code.length == 0 || o.terminalAsset.code.length == 0 || o.controller.code.length == 0
                || o.ledger.code.length == 0 || bridge != address(0)
                || (family != 4 && o.intermediateAsset != address(0))
        ) {
            o.error = Reason.NATIVE_STATE_MISMATCH;
            return;
        }
        if (o.venue.codehash != expected) {
            o.error = Reason.RUNTIME_CHANGED;
            return;
        }
        if (
            _address(o, o.adapter, "asset()") != o.terminalAsset || _address(o, o.venue, "asset()") != o.terminalAsset
                || _address(o, o.ledger, "vault()") != o.adapter
        ) {
            if (o.error == Reason.NONE) o.error = Reason.NATIVE_STATE_MISMATCH;
        }
        // The ticket is static ABI: 23 words. No attacker-selected return bytes are allocated.
        uint256[] memory t =
            _readBounded(o, o.ledger, abi.encodeWithSignature("ticket(uint256)", ticketId), 23, TICKET_READ_GAS);
        if (o.error != Reason.NONE) return;
        if (
            t[0] > type(uint8).max || t[1] > 4 || t[19] > type(uint64).max || t[20] > type(uint64).max
                || t[21] > type(uint64).max
        ) {
            o.error = Reason.MALFORMED;
            return;
        }
        for (uint256 i = 2; i <= 6; ++i) {
            if (t[i] > type(uint160).max) {
                o.error = Reason.MALFORMED;
                return;
            }
        }
        if (
            t[0] != capabilities || (t[1] != 1 && t[1] != 2) || address(uint160(t[2])) != o.venue
                || address(uint160(t[3])) != o.terminalAsset || address(uint160(t[4])) != o.intermediateAsset
                || t[5] != 0 || address(uint160(t[6])) != o.controller || t[7] == 0
        ) {
            o.error = Reason.NATIVE_STATE_MISMATCH;
            return;
        }
        o.externalKey = bytes32(t[7]);
        o.ticketCapabilities = t[0];
        o.ticketStaleAt = t[21];
        o.ticketAttempts = t[22];
        // Every candidate action first observes these balances in the adapter. Read availability
        // is observable even though future transfer/claim behavior cannot be established here.
        _balance(o, o.venue, o.adapter);
        _balance(o, o.terminalAsset, o.adapter);
        _balance(o, o.terminalAsset, o.controller);
    }

    function _scheduled(Observation memory o, Result memory r) private view returns (Result memory) {
        _get(o, o.adapter, "requestEpoch()");
        uint256[] memory s = _read(o, o.venue, abi.encodeWithSignature("status(address)", o.adapter), 2);
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (s[0] == 0) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        r.notBefore = s[0];
        bool mature = block.timestamp >= s[0];
        if (!mature) {
            r.phase = Phase.WAITING;
            r.reason = Reason.NOT_MATURE;
        } else {
            // Neither private snapshot can be compared from the current public adapter ABI.
            r.phase = Phase.CALLABLE;
            r.reason = Reason.PRIVATE_SNAPSHOT_UNAVAILABLE;
            r.action = Action.FINALIZE_EXIT;
        }
        return _finish(o, r, mature);
    }

    function _pull(Observation memory o, Result memory r, bool cancellable) private view returns (Result memory) {
        uint256 requestId = _get(o, o.adapter, "activeRequestId()");
        uint256 remaining = _get(o, o.adapter, cancellable ? "activeRemainingReceiptUnits()" : "activeRemainingClaim()");
        _get(o, o.adapter, "requestEpoch()");
        _get(o, o.adapter, "progressIndex()");
        uint256[] memory s =
            _read(o, o.venue, abi.encodeWithSignature("status(address,uint256)", o.adapter, requestId), 2);
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (s[1] > (cancellable ? 3 : 1)) return _unknown(r, Reason.MALFORMED);
        if (remaining == 0 || s[0] != remaining || s[1] != (cancellable ? 1 : 0)) {
            return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        }
        r.phase = Phase.CALLABLE;
        r.reason = Reason.CLAIMABILITY_UNAVAILABLE;
        r.action = Action.PROGRESS_EXIT;
        return _finish(o, r, false);
    }

    function _intermediate(Observation memory o, Result memory r) private view returns (Result memory) {
        uint256 requestId = _get(o, o.adapter, "activeRequestId()");
        uint256 remaining = _get(o, o.adapter, "activeRemainingClaim()");
        uint256 outstanding = _get(o, o.adapter, "activeOutstandingIntermediate()");
        uint256 terminalWord = _get(o, o.adapter, "nativeTerminal()");
        _get(o, o.adapter, "requestEpoch()");
        _get(o, o.adapter, "progressIndex()");
        address converter = _address(o, o.adapter, "converter()");
        bytes32 converterHash = bytes32(_get(o, o.adapter, "converterRuntimeCodehash()"));
        uint256[] memory s =
            _read(o, o.venue, abi.encodeWithSignature("status(address,uint256)", o.adapter, requestId), 2);
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (terminalWord > 1 || s[1] > 1) return _unknown(r, Reason.MALFORMED);
        if (s[0] != remaining || s[1] != terminalWord || (s[1] == 1) != (remaining == 0)) {
            return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        }
        if (
            converter.code.length == 0 || o.intermediateAsset.code.length == 0 || o.intermediateAsset == o.terminalAsset
        ) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        if (converter.codehash != converterHash) return _unknown(r, Reason.RUNTIME_CHANGED);
        if (
            _address(o, converter, "inputAsset()") != o.intermediateAsset
                || _address(o, converter, "outputAsset()") != o.terminalAsset
        ) {
            if (o.error == Reason.NONE) o.error = Reason.NATIVE_STATE_MISMATCH;
        }
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        // Both native claim and conversion snapshot both intermediate-token holders.
        // Observe availability and fingerprint the values even when no input is yet outstanding.
        uint256 physical = _balance(o, o.intermediateAsset, o.adapter);
        _balance(o, o.intermediateAsset, o.controller);
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (terminalWord == 0) {
            r.phase = Phase.CALLABLE;
            r.reason = Reason.CLAIMABILITY_UNAVAILABLE;
            r.action = Action.CLAIM_INTERMEDIATE;
        } else if (outstanding != 0) {
            if (physical < outstanding) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
            r.phase = Phase.CALLABLE;
            r.reason = Reason.CLAIMABILITY_UNAVAILABLE;
            r.action = Action.CONVERT_INTERMEDIATE;
            r.actionAmount = outstanding;
        } else {
            // A terminal native request without units has no permissionless conversion candidate.
            r.phase = Phase.WAITING;
            r.reason = Reason.NO_OBJECTIVE_PROGRESS;
        }
        return _finish(o, r, false);
    }

    function _push(Observation memory o, Result memory r) private view returns (Result memory) {
        uint256 requestId = _get(o, o.adapter, "activeNativeRequestId()");
        uint256 remaining = _get(o, o.adapter, "activeRemainingUnits()");
        uint256 paid = _get(o, o.adapter, "activeCumulativePaid()");
        uint256 inert = _get(o, o.adapter, "inertTerminalBalance()");
        _get(o, o.adapter, "receiptIndex()");
        _get(o, o.adapter, "stateIndex()");
        uint256 physical = _balance(o, o.terminalAsset, o.adapter);
        uint256[] memory s =
            _read(o, o.venue, abi.encodeWithSignature("status(address,uint256)", o.adapter, requestId), 3);
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (s[2] > 1) return _unknown(r, Reason.MALFORMED);
        if (requestId == 0 || remaining == 0 || s[0] > remaining || s[1] < paid || (s[2] == 1) != (s[0] == 0)) {
            return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        }
        uint256 receipt = s[1] - paid;
        if (physical < inert || physical - inert < receipt) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        bool progress = s[0] < remaining || receipt != 0;
        if (progress) {
            r.phase = Phase.READY;
            r.action = Action.CHECKPOINT_EXIT;
        } else {
            r.phase = Phase.WAITING;
            r.reason = Reason.NO_OBJECTIVE_PROGRESS;
        }
        return _finish(o, r, false);
    }

    function _auction(Observation memory o, Result memory r) private view returns (Result memory) {
        bytes32 root = bytes32(_get(o, o.adapter, "activeWorkRoot()"));
        uint256 remaining = _get(o, o.adapter, "activeRemainingUnits()");
        uint256 paid = _get(o, o.adapter, "activeCumulativePaid()");
        uint256 deadline = _get(o, o.adapter, "activeDeadline()");
        uint256 inert = _get(o, o.adapter, "inertTerminalBalance()");
        _get(o, o.adapter, "workEpoch()");
        _get(o, o.adapter, "attemptIndex()");
        _get(o, o.adapter, "receiptIndex()");
        _get(o, o.adapter, "stateIndex()");
        uint256 physical = _balance(o, o.terminalAsset, o.adapter);
        uint256[] memory s = _read(o, o.venue, abi.encodeWithSignature("status(address,bytes32)", o.adapter, root), 5);
        uint256[] memory attempt = _read(
            o, o.venue, abi.encodeWithSignature("attemptState(address,bytes32,bytes32)", o.adapter, root, r.workKey), 1
        );
        if (o.error != Reason.NONE) return _unknown(r, o.error);
        if (deadline > type(uint64).max || s[3] > type(uint64).max || s[4] > 1 || attempt[0] > 2) {
            return _unknown(r, Reason.MALFORMED);
        }
        bool terminal = s[4] == 1;
        if (root == 0 || remaining == 0 || deadline == 0 || s[1] > remaining || s[2] < paid) {
            return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        }
        if (terminal) {
            if (s[0] != 0 || s[1] != 0 || attempt[0] != 2) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        } else if (bytes32(s[0]) != r.workKey || s[1] == 0 || s[3] != deadline || attempt[0] != 1) {
            return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
        }
        uint256 receipt = s[2] - paid;
        bool expired = block.timestamp >= deadline;
        bool progress = s[1] < remaining || receipt != 0 || terminal;
        if (progress) {
            // Checkpoint consumes observed receipts and preserves the recorded inert balance.
            // Rekick merely snapshots balances; depleted inert backing cannot block that path.
            if (physical < inert || physical - inert < receipt) return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
            r.phase = Phase.READY;
            r.action = Action.CHECKPOINT_EXIT;
        } else if (expired) {
            // Observable ledger gates only. A future returned attempt/key/deadline cannot be
            // preflighted here, so READY is still an observation rather than an execution proof.
            if (
                (o.ticketCapabilities & 0x08) == 0 || o.ticketStaleAt == 0 || o.ticketStaleAt != deadline
                    || block.timestamp < o.ticketStaleAt || block.timestamp > type(uint64).max
                    || o.ticketAttempts == type(uint256).max
            ) {
                return _unknown(r, Reason.NATIVE_STATE_MISMATCH);
            }
            r.notBefore = deadline;
            // Above checks establish the complete unchanged active attempt required by rekickExit.
            r.phase = Phase.READY;
            r.action = Action.REKICK_EXIT;
        } else {
            r.notBefore = deadline;
            r.phase = Phase.WAITING;
            r.reason = Reason.NOT_MATURE;
        }
        return _finish(o, r, progress || expired);
    }

    function _get(Observation memory o, address target, string memory signature) private view returns (uint256) {
        uint256[] memory words = _read(o, target, abi.encodeWithSignature(signature), 1);
        return words[0];
    }

    function _address(Observation memory o, address target, string memory signature) private view returns (address) {
        uint256 word = _get(o, target, signature);
        if (word > type(uint160).max && o.error == Reason.NONE) o.error = Reason.MALFORMED;
        return address(uint160(word));
    }

    function _balance(Observation memory o, address token, address account) private view returns (uint256) {
        uint256[] memory words = _read(o, token, abi.encodeWithSignature("balanceOf(address)", account), 1);
        return words[0];
    }

    /// @dev All callers supply a fixed word count and fixed selector. A malicious callee can
    ///      neither induce unbounded returndata allocation nor have its revert bytes copied.
    function _read(Observation memory o, address target, bytes memory input, uint256 count)
        private
        view
        returns (uint256[] memory words)
    {
        return _readBounded(o, target, input, count, READ_GAS);
    }

    function _readBounded(Observation memory o, address target, bytes memory input, uint256 count, uint256 gasLimit)
        private
        view
        returns (uint256[] memory words)
    {
        words = new uint256[](count);
        if (o.error != Reason.NONE) return words;
        bool ok;
        uint256 size;
        uint256 expected = count * 32;
        assembly ("memory-safe") {
            ok := staticcall(gasLimit, target, add(input, 32), mload(input), 0, 0)
            size := returndatasize()
            if and(ok, eq(size, expected)) { returndatacopy(add(words, 32), 0, expected) }
        }
        if (!ok) o.error = Reason.READ_FAILED;
        else if (size != expected) o.error = Reason.MALFORMED;
        else o.digest = keccak256(abi.encode(o.digest, target, target.codehash, keccak256(input), words));
    }

    function _unknown(Result memory r, Reason reason) private pure returns (Result memory) {
        r.phase = Phase.UNKNOWN;
        r.target = address(0);
        r.reason = reason;
        r.stateVersion = bytes32(0);
        r.action = Action.NONE;
        r.actionAmount = 0;
        return r;
    }

    function _finish(Observation memory o, Result memory r, bool timeEligible) private pure returns (Result memory) {
        r.target = r.action == Action.NONE ? address(0) : o.adapter;
        r.stateVersion = keccak256(
            abi.encode(
                o.digest, r.ticketId, r.workKey, r.phase, r.reason, r.notBefore, r.action, r.actionAmount, timeEligible
            )
        );
        return r;
    }
}
