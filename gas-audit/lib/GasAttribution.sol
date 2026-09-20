// SPDX-License-Identifier: MIT
pragma solidity >=0.8.19 <0.9.0;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

/// @title  GasAttribution
/// @notice Gas-attribution harness shared by the Membrane and Morpho Blue
///         liquidation gas audits.
///
///         A raw gas number ("liquidate costs N gas") is not comparable across
///         two protocols with different organ counts — it has to be decomposed
///         into the primitives that actually price it:
///
///           * cross-contract calls  (700 warm / 2600 cold account access)
///           * cold vs warm SLOADs   (2100 vs 100)
///           * SSTORE class          (20000 / 5000 / 2900+refund / 100 no-op)
///           * LOG topics + data     (375/topic, 8/byte)
///
///         `attrStart()` / `attrStop()` bracket exactly the measured call and
///         emit that decomposition per labelled account, plus overall log
///         totals, to `gas-audit/results/attr-<scenario>.json` and to stdout.
///
/// @dev    DELIBERATELY DEPENDENCY-FREE. This file is compiled under BOTH the
///         default profile (solc 0.8.28, contracts/) and the `morpho` profile
///         (solc 0.8.19, lib/morpho-blue/) — hence the floating
///         `>=0.8.19 <0.9.0` pragma and the forge-std-only import set. Do NOT
///         import anything from `contracts/` or `lib/morpho-blue/` here.
///
///         Requires in foundry.toml [profile.default]:
///           fs_permissions = [{ access = "read-write", path = "./gas-audit/results" }]
abstract contract GasAttribution {
    // forge-std's `Test` already declares `vm`; use a private alias so this
    // contract can be mixed into a `Test` without shadowing it.
    address private constant _CHEAT_ADDR = 0x7109709ECfa91a80626fF3989D68f67F5b1DD12D;
    address private constant _CONSOLE_ADDR = 0x000000000000000000636F6e736F6c652e6c6f67;
    Vm private constant _AVM = Vm(_CHEAT_ADDR);

    bytes32 private constant _TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");

    string internal constant ATTR_DIR = "./gas-audit/results";

    /// @dev Per-account decomposition of one measured call.
    struct AttrAccount {
        address account;
        string label;
        // CALL / STATICCALL / DELEGATECALL / CALLCODE entries INTO this account,
        // excluding the outermost (depth == minDepth) entry of the recording.
        uint256 callsIn;
        uint256 staticCallsIn;
        uint256 delegateCallsIn;
        // Storage reads. "cold" == first touch of (account, slot) in this
        // recording; a slot WRITTEN before being read counts as already touched,
        // so the later read is warm (matches EVM access-list semantics).
        uint256 coldSloads;
        uint256 warmSloads;
        // Distinct (account, slot) pairs touched at all (reads + writes).
        uint256 uniqueSlots;
        // SSTORE classes by (previousValue, newValue).
        uint256 sstoreZeroToNonzero; // 20_000 gas
        uint256 sstoreNonzeroToNonzero; // 5_000 gas (value changed)
        uint256 sstoreNonzeroToZero; // 5_000 gas + 4_800 refund
        uint256 sstoreNoop; // previousValue == newValue -> 100 gas
    }

    /// @dev Recording-wide totals.
    struct AttrTotals {
        uint256 accessEntries; // non-reverted AccountAccess entries considered
        uint256 topLevelExcluded; // entries dropped as the outermost test->target call
        uint256 totalCalls; // all call-kind entries (incl. unlabelled accounts)
        // Call-kind entries whose frame REVERTED. These are excluded from every
        // other counter (their storage effects are rolled back) but they are NOT
        // free: the caller still paid for the frame and everything inside it up
        // to the revert. A non-zero value here means the measured number
        // contains work that changed nothing — a `try/catch` probe, a failing
        // optional hook — and the audit must say so rather than silently
        // attributing that gas to the successful path.
        uint256 revertedCalls;
        uint256 totalLogs;
        uint256 totalLogDataBytes;
        uint256 totalTopics;
        uint256 transferLogs;
        // `vm.lastCallGas().gasRefunded` for the measured call, sampled as the
        // FIRST statement of `attrStop` (before any other cheatcode runs).
        // SSTORE x->0 clears accrue 4,800 each; the refund is capped at
        // gasUsed/5 (EIP-3529), so a headline gas number is NOT the same as the
        // gas the keeper is billed. Signed because the cheatcode is.
        int256 gasRefunded;
    }

    // (account, slot) -> the attribution run in which it was first touched.
    mapping(address => mapping(bytes32 => uint256)) private _slotSeenRun;
    uint256 private _attrRun;

    // Emitters of the ERC20 Transfer logs seen in the last recording.
    address[] private _transferEmitters;

    // -----------------------------------------------------------------
    // public API
    // -----------------------------------------------------------------

    /// @notice Begin recording. Call IMMEDIATELY before the measured call —
    ///         anything between here and `attrStop` is attributed.
    function attrStart() internal {
        _attrRun += 1;
        delete _transferEmitters;
        _AVM.recordLogs();
        _AVM.startStateDiffRecording();
    }

    /// @notice Stop recording, decompose, write JSON, log a compact summary.
    /// @param scenario Scenario id; becomes `attr-<scenario>.json`.
    /// @param accounts Accounts to attribute (unlabelled accounts still count
    ///        toward the totals and toward cold/warm slot bookkeeping).
    /// @param labels   Parallel to `accounts`.
    function attrStop(string memory scenario, address[] memory accounts, string[] memory labels) internal {
        require(accounts.length == labels.length, "GasAttribution: length mismatch");

        // FIRST: sample the refund register. Every later statement in this
        // function is a cheatcode call, and reading it afterwards would risk
        // sampling the wrong frame.
        int256 refunded = _AVM.lastCallGas().gasRefunded;

        VmSafe.AccountAccess[] memory accesses = _AVM.stopAndReturnStateDiff();
        VmSafe.Log[] memory logs = _AVM.getRecordedLogs();

        AttrAccount[] memory rows = new AttrAccount[](accounts.length);
        for (uint256 i; i < accounts.length; ++i) {
            rows[i].account = accounts[i];
            rows[i].label = labels[i];
        }

        AttrTotals memory tot;
        tot.gasRefunded = refunded;
        uint64 minDepth = _minDepth(accesses);

        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory a = accesses[i];
            if (a.reverted) {
                if (_isCallKind(a.kind) && a.account != _CHEAT_ADDR && a.account != _CONSOLE_ADDR) {
                    tot.revertedCalls += 1;
                }
                continue;
            }
            if (a.account == _CHEAT_ADDR || a.account == _CONSOLE_ADDR) continue;
            tot.accessEntries += 1;

            if (_isCallKind(a.kind)) {
                if (a.depth == minDepth) {
                    // The outermost test -> target call. Excluded: it is the
                    // measurement boundary, not an internal hop.
                    tot.topLevelExcluded += 1;
                } else {
                    tot.totalCalls += 1;
                    int256 idx = _indexOf(accounts, a.account);
                    if (idx >= 0) {
                        uint256 u = uint256(idx);
                        rows[u].callsIn += 1;
                        if (a.kind == VmSafe.AccountAccessKind.StaticCall) rows[u].staticCallsIn += 1;
                        else if (a.kind == VmSafe.AccountAccessKind.DelegateCall) rows[u].delegateCallsIn += 1;
                    }
                }
            }

            _accumulateStorage(a, accounts, rows);
        }

        _accumulateLogs(logs, tot);
        _emitSummary(scenario, rows, tot);
        _writeJson(scenario, rows, tot);
    }

    // -----------------------------------------------------------------
    // slot-level dump (variable attribution)
    // -----------------------------------------------------------------

    /// @notice Begin a slot-level recording. Twin of `attrStart()` but without
    ///         the log recorder — the output is one JSONL row per storage
    ///         access, in execution order, so a downstream mapper can attribute
    ///         each slot to a declared variable.
    function slotsStart() internal {
        _attrRun += 1;
        _AVM.startStateDiffRecording();
    }

    /// @notice Stop the slot recording and write
    ///         `gas-audit/results/slots-<scenario><ATTR_SUFFIX>.jsonl`.
    /// @dev    One row per non-reverted `StorageAccess`, in execution order:
    ///           seq, depth, ctx (the frame whose code ran), label, account,
    ///           slot, isWrite, prev, new, cold
    ///         `cold` == first touch of (account, slot) in THIS recording, with
    ///         the same access-list semantics `attrStop` uses (a slot written
    ///         before being read counts as already touched).
    ///         Accounts absent from `accounts` are still dumped; their label is
    ///         their address.
    function slotsStop(string memory scenario, address[] memory accounts, string[] memory labels) internal {
        require(accounts.length == labels.length, "GasAttribution: length mismatch");

        VmSafe.AccountAccess[] memory accesses = _AVM.stopAndReturnStateDiff();

        string memory suffix = _AVM.envOr("ATTR_SUFFIX", string(""));
        string memory path = string.concat(ATTR_DIR, "/slots-", scenario, suffix, ".jsonl");
        _AVM.writeFile(path, "");

        uint256 seq;
        uint256 writes;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory a = accesses[i];
            if (a.reverted) continue;
            if (a.account == _CHEAT_ADDR || a.account == _CONSOLE_ADDR) continue;

            for (uint256 j; j < a.storageAccesses.length; ++j) {
                VmSafe.StorageAccess memory s = a.storageAccesses[j];
                if (s.reverted) continue;

                bool firstTouch = _slotSeenRun[s.account][s.slot] != _attrRun;
                if (firstTouch) _slotSeenRun[s.account][s.slot] = _attrRun;

                _AVM.writeLine(path, _slotRow(seq, a, s, firstTouch, accounts, labels));
                seq += 1;
                if (s.isWrite) writes += 1;
            }
        }
        console2.log(string.concat("=== SLOTS ", scenario, " rows=", _ustr(seq), " writes=", _ustr(writes)));
        console2.log(string.concat("    -> ", path));
    }

    function _slotRow(
        uint256 seq,
        VmSafe.AccountAccess memory a,
        VmSafe.StorageAccess memory s,
        bool firstTouch,
        address[] memory accounts,
        string[] memory labels
    ) private pure returns (string memory) {
        string memory head = string.concat(
            '{"seq":',
            _ustr(seq),
            ',"depth":',
            _ustr(uint256(a.depth)),
            ',"ctx":"',
            _AVM.toString(a.account),
            '","label":"',
            _labelOf(accounts, labels, s.account),
            '","account":"',
            _AVM.toString(s.account),
            '"'
        );
        return string.concat(
            head,
            ',"slot":"',
            _AVM.toString(s.slot),
            '","isWrite":',
            s.isWrite ? "true" : "false",
            ',"prev":"',
            _AVM.toString(s.previousValue),
            '","new":"',
            _AVM.toString(s.newValue),
            '","cold":',
            firstTouch ? "true" : "false",
            "}"
        );
    }

    function _labelOf(address[] memory accounts, string[] memory labels, address x)
        private
        pure
        returns (string memory)
    {
        int256 idx = _indexOf(accounts, x);
        if (idx < 0) return _AVM.toString(x);
        return labels[uint256(idx)];
    }

    // -----------------------------------------------------------------
    // internals
    // -----------------------------------------------------------------

    /// @dev Storage accesses are recorded in execution order across ALL entries
    ///      (including `Resume` entries, which carry the parent context's
    ///      accesses after a sub-call returns) — so a single in-order pass over
    ///      every entry sees each SLOAD/SSTORE exactly once.
    function _accumulateStorage(
        VmSafe.AccountAccess memory a,
        address[] memory accounts,
        AttrAccount[] memory rows
    ) private {
        for (uint256 j; j < a.storageAccesses.length; ++j) {
            VmSafe.StorageAccess memory s = a.storageAccesses[j];
            if (s.reverted) continue;

            bool firstTouch = _slotSeenRun[s.account][s.slot] != _attrRun;
            if (firstTouch) _slotSeenRun[s.account][s.slot] = _attrRun;

            int256 idx = _indexOf(accounts, s.account);
            if (idx < 0) continue; // unlabelled: bookkeeping only
            AttrAccount memory r = rows[uint256(idx)];

            if (firstTouch) r.uniqueSlots += 1;

            if (!s.isWrite) {
                if (firstTouch) r.coldSloads += 1;
                else r.warmSloads += 1;
            } else {
                if (s.previousValue == s.newValue) r.sstoreNoop += 1;
                else if (s.previousValue == bytes32(0)) r.sstoreZeroToNonzero += 1;
                else if (s.newValue == bytes32(0)) r.sstoreNonzeroToZero += 1;
                else r.sstoreNonzeroToNonzero += 1;
            }
        }
    }

    function _accumulateLogs(VmSafe.Log[] memory logs, AttrTotals memory tot) private {
        tot.totalLogs = logs.length;
        for (uint256 i; i < logs.length; ++i) {
            tot.totalTopics += logs[i].topics.length;
            tot.totalLogDataBytes += logs[i].data.length;
            if (logs[i].topics.length > 0 && logs[i].topics[0] == _TRANSFER_TOPIC) {
                tot.transferLogs += 1;
                _transferEmitters.push(logs[i].emitter);
            }
        }
    }

    function _minDepth(VmSafe.AccountAccess[] memory accesses) private pure returns (uint64 m) {
        m = type(uint64).max;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory a = accesses[i];
            if (a.reverted) continue;
            if (a.account == _CHEAT_ADDR || a.account == _CONSOLE_ADDR) continue;
            if (!_isCallKind(a.kind)) continue; // `Resume` shares the parent depth
            if (a.depth < m) m = a.depth;
        }
    }

    function _isCallKind(VmSafe.AccountAccessKind k) private pure returns (bool) {
        return k == VmSafe.AccountAccessKind.Call || k == VmSafe.AccountAccessKind.StaticCall
            || k == VmSafe.AccountAccessKind.DelegateCall || k == VmSafe.AccountAccessKind.CallCode;
    }

    function _indexOf(address[] memory xs, address x) private pure returns (int256) {
        for (uint256 i; i < xs.length; ++i) {
            if (xs[i] == x) return int256(i);
        }
        return -1;
    }

    // -----------------------------------------------------------------
    // reporting
    // -----------------------------------------------------------------

    function _emitSummary(string memory scenario, AttrAccount[] memory rows, AttrTotals memory tot) private view {
        console2.log("=== ATTR", scenario, "===");
        console2.log(
            string.concat(
                "  logs=",
                _ustr(tot.totalLogs),
                " topics=",
                _ustr(tot.totalTopics),
                " dataBytes=",
                _ustr(tot.totalLogDataBytes),
                " erc20Transfers=",
                _ustr(tot.transferLogs)
            )
        );
        console2.log(
            string.concat(
                "  internalCalls=",
                _ustr(tot.totalCalls),
                " revertedCalls=",
                _ustr(tot.revertedCalls),
                " accessEntries=",
                _ustr(tot.accessEntries),
                " topLevelExcluded=",
                _ustr(tot.topLevelExcluded),
                " gasRefunded=",
                _istr(tot.gasRefunded)
            )
        );
        for (uint256 i; i < rows.length; ++i) {
            AttrAccount memory r = rows[i];
            console2.log(
                string.concat(
                    "  ",
                    r.label,
                    ": callsIn=",
                    _ustr(r.callsIn),
                    "(s",
                    _ustr(r.staticCallsIn),
                    "/d",
                    _ustr(r.delegateCallsIn),
                    ") sload cold=",
                    _ustr(r.coldSloads),
                    " warm=",
                    _ustr(r.warmSloads),
                    " slots=",
                    _ustr(r.uniqueSlots)
                )
            );
            console2.log(
                string.concat(
                    "      sstore 0->x=",
                    _ustr(r.sstoreZeroToNonzero),
                    " x->y=",
                    _ustr(r.sstoreNonzeroToNonzero),
                    " x->0=",
                    _ustr(r.sstoreNonzeroToZero),
                    " noop=",
                    _ustr(r.sstoreNoop)
                )
            );
        }
    }

    function _writeJson(string memory scenario, AttrAccount[] memory rows, AttrTotals memory tot) private {
        // Hand-rolled so the shape is exactly what the audit parser expects and
        // does not depend on cheatcode JSON-object nesting quirks.
        string memory j = string.concat('{"scenario":"', scenario, '",');
        j = string.concat(
            j,
            '"totals":{',
            '"accessEntries":',
            _ustr(tot.accessEntries),
            ',"topLevelExcluded":',
            _ustr(tot.topLevelExcluded),
            ',"internalCalls":',
            _ustr(tot.totalCalls),
            ',"revertedCalls":',
            _ustr(tot.revertedCalls),
            ',"gasRefunded":',
            _istr(tot.gasRefunded),
            ',"logs":',
            _ustr(tot.totalLogs),
            ',"logTopics":',
            _ustr(tot.totalTopics),
            ',"logDataBytes":',
            _ustr(tot.totalLogDataBytes),
            ',"erc20TransferLogs":',
            _ustr(tot.transferLogs),
            "},"
        );

        j = string.concat(j, '"transferEmitters":[');
        for (uint256 i; i < _transferEmitters.length; ++i) {
            j = string.concat(j, '"', _AVM.toString(_transferEmitters[i]), '"');
            if (i + 1 < _transferEmitters.length) j = string.concat(j, ",");
        }
        j = string.concat(j, '],"accounts":[');

        for (uint256 i; i < rows.length; ++i) {
            j = string.concat(j, _rowJson(rows[i]));
            if (i + 1 < rows.length) j = string.concat(j, ",");
        }
        j = string.concat(j, "]}");

        // ATTR_SUFFIX keeps an `--isolate` run from overwriting the
        // non-isolated one (the two modes measure different call framings and
        // the audit reports both).
        string memory suffix = _AVM.envOr("ATTR_SUFFIX", string(""));
        _AVM.writeFile(string.concat(ATTR_DIR, "/attr-", scenario, suffix, ".json"), j);
    }

    function _rowJson(AttrAccount memory r) private pure returns (string memory) {
        string memory a = string.concat(
            '{"label":"',
            r.label,
            '","account":"',
            _AVM.toString(r.account),
            '","callsIn":',
            _ustr(r.callsIn),
            ',"staticCallsIn":',
            _ustr(r.staticCallsIn),
            ',"delegateCallsIn":',
            _ustr(r.delegateCallsIn)
        );
        return string.concat(
            a,
            ',"coldSloads":',
            _ustr(r.coldSloads),
            ',"warmSloads":',
            _ustr(r.warmSloads),
            ',"uniqueSlots":',
            _ustr(r.uniqueSlots),
            ',"sstoreZeroToNonzero":',
            _ustr(r.sstoreZeroToNonzero),
            ',"sstoreNonzeroToNonzero":',
            _ustr(r.sstoreNonzeroToNonzero),
            ',"sstoreNonzeroToZero":',
            _ustr(r.sstoreNonzeroToZero),
            ',"sstoreNoop":',
            _ustr(r.sstoreNoop),
            "}"
        );
    }

    function _ustr(uint256 v) private pure returns (string memory) {
        return _AVM.toString(v);
    }

    function _istr(int256 v) private pure returns (string memory) {
        return _AVM.toString(v);
    }
}
