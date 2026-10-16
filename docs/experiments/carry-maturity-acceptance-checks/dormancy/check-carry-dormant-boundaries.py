#!/usr/bin/env python3
"""Fail if intentionally dormant carry surfaces are activated in production.

The carry substrate deliberately ships before its payment/rate/async-exit
consumers.  This source gate preserves that staging boundary without banning
the APIs themselves: tests, interfaces, and the contracts that define the
surfaces remain free to exercise and document them.

Checked production roots: ``contracts/`` and ``script/``.

Checked activation shapes:
  * calls to ``CuratorCarryLedger.recordConvertedReward``;
  * calls to ``SacrificeLedger.recordPaidLenderYield`` or
    ``SacrificeLedger.consumePaidLenderYield``;
  * calls to any non-view function declared by ``IAsyncExitLedger``;
  * typed calls to ``ICuratorYieldLiabilityLedger.initialize``,
    ``recordRecognitions``, ``recordFunding``, or ``recordCancellations``;
  * typed calls to public/external mutators on ``PendingUserYieldLedger``;
  * typed calls to any non-view function declared by
    ``IKeeperExecutionReserveLedger``;
  * typed/low-level calls to any non-view function declared by
    ``IKeeperWorkRootLedger``;
  * typed calls to any non-view function declared by
    ``IPairedRevenueCreditLedger``;
  * typed calls to any non-view function declared by
    ``ILenderYieldAllocationLedger``;
  * typed calls to any non-view function declared by
    ``IPositionCarryExposureLedger``;
  * ``IBridgeRecoveryLedger`` initialization outside CuratorVaultFactory,
    ownership/debit recording outside CuratorBondEscrow, and recovery funding
    anywhere in production;
  * typed/low-level calls to mutators derived from
    ``DirectVenueFamilyFactory``;
  * typed/low-level calls to ``SynchronousTerminal4626Factory.createTerminal``;
  * typed/low-level calls to ``ScheduledOneShot4626Factory.createTerminal``;
  * typed/low-level calls to ``IScheduledOneShot4626.requestExit`` or
    ``IScheduledOneShot4626.finalizeExit``;
  * typed/low-level calls to ``StreamingClaim4626Factory.createTerminal``;
  * typed/low-level calls to ``IStreamingClaim4626.requestExit`` or
    ``IStreamingClaim4626.progressExit``;
  * typed/low-level calls to ``AuctionStreaming4626Factory.createTerminal``;
  * typed/low-level calls to ``IAuctionStreaming4626.startExit``,
    ``IAuctionStreaming4626.checkpointExit``, or
    ``IAuctionStreaming4626.rekickExit``;
  * typed/low-level calls to ``IntermediateSettlement4626Factory.createTerminal``;
  * typed/low-level calls to ``IIntermediateSettlement4626.requestExit``,
    ``IIntermediateSettlement4626.claimIntermediate``, or
    ``IIntermediateSettlement4626.convertIntermediate``;
  * typed/low-level calls to ``CancellableStreaming4626Factory.createTerminal``;
  * typed/low-level calls to ``ICancellableStreaming4626.requestExit``,
    ``ICancellableStreaming4626.progressExit``, or
    ``ICancellableStreaming4626.cancelExit``;
  * typed/low-level calls to ``PushStreaming4626Factory.createTerminal``;
  * typed/low-level calls to ``IPushStreaming4626.requestExit`` or
    ``IPushStreaming4626.checkpointExit``;
  * production consumption of ``IAsyncAdapterDescriptor.conforms``;
  * local interfaces that transitively inherit any dormant interface;
  * typed ABI selector/``abi.encodeCall`` references for every ledger above;
  * exact canonical direct/constant ``abi.encodeWithSignature`` dispatch and
    direct ``keccak256`` selector derivation for every dormant mutator;
  * production construction of ``AsyncExitLedger``,
    ``CuratorYieldLiabilityLedger``, ``PendingUserYieldLedger``,
    ``KeeperExecutionReserveLedger``, ``PairedRevenueCreditLedger``,
    ``KeeperWorkRootLedger``,
    ``LenderYieldAllocationLedger``, ``PositionCarryExposureLedger``,
    ``DirectVenueFamilyFactory``,
    ``DirectVenueFamilyBinding``, ``SynchronousTerminal4626Factory``,
    ``SynchronousTerminal4626``, ``ScheduledOneShot4626Factory``,
    ``ScheduledOneShot4626``, ``StreamingClaim4626Factory``,
    ``StreamingClaim4626``, ``AuctionStreaming4626Factory``,
    ``AuctionStreaming4626``, ``IntermediateSettlement4626Factory``,
    ``IntermediateSettlement4626``, ``CancellableStreaming4626Factory``,
    ``CancellableStreaming4626``, ``PushStreaming4626Factory``,
    ``PushStreaming4626``, or ``AsyncAdapterDescriptor``.

Comments and strings are blanked while preserving offsets, and typed ledger
member calls are reported only when the receiver is an explicit ledger cast or
a variable, indexed mapping value, or immediate function result declared with
the ledger type. Locally declared interfaces are treated as dormant types only
for methods whose full canonical ABI signatures match a dormant signature.
Thus an unrelated ``queue.open()`` or same-name overload does not make the gate
brittle. The named economic endpoints are
intentionally receiver-agnostic: introducing another production method with
one of those names requires an explicit detector review. Arbitrary runtime
construction of function-signature strings is outside this lexical gate.
The scheduled one-shot, pull-only streaming, auction-streaming, and
intermediate-settlement families are canonical venue-execution surfaces; their
exact factory and child mutators are pinned here. Future execution families
must extend this detector atomically rather than relying on guessed ABIs.

Usage:
    python3 scripts/check-carry-dormant-boundaries.py
    python3 scripts/check-carry-dormant-boundaries.py --self-test

Exit codes: 0 = clean, 1 = dormant boundary crossed/self-test failed,
2 = tooling error.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path


REPO = Path(__file__).resolve().parent.parent
PRODUCTION_ROOTS = (REPO / "contracts", REPO / "script")
ASYNC_INTERFACE = REPO / "contracts" / "interfaces" / "IAsyncExitLedger.sol"
LIABILITY_INTERFACE = REPO / "contracts" / "interfaces" / "ICuratorYieldLiabilityLedger.sol"
PENDING_CONTRACT = REPO / "contracts" / "vaults" / "PendingUserYieldLedger.sol"
CARRY_INTERFACE = REPO / "contracts" / "interfaces" / "ICuratorCarryLedger.sol"
KEEPER_INTERFACE = REPO / "contracts" / "interfaces" / "IKeeperExecutionReserveLedger.sol"
WORK_ROOT_INTERFACE = REPO / "contracts" / "interfaces" / "IKeeperWorkRootLedger.sol"
WORK_ROOT_CONTRACT = REPO / "contracts" / "vaults" / "KeeperWorkRootLedger.sol"
CREDIT_INTERFACE = REPO / "contracts" / "interfaces" / "IPairedRevenueCreditLedger.sol"
ALLOCATION_INTERFACE = REPO / "contracts" / "interfaces" / "ILenderYieldAllocationLedger.sol"
ALLOCATION_CONTRACT = REPO / "contracts" / "vaults" / "LenderYieldAllocationLedger.sol"
POSITION_INTERFACE = REPO / "contracts" / "interfaces" / "IPositionCarryExposureLedger.sol"
POSITION_CONTRACT = REPO / "contracts" / "vaults" / "PositionCarryExposureLedger.sol"
RECOVERY_INTERFACE = REPO / "contracts" / "interfaces" / "IBridgeRecoveryLedger.sol"
RECOVERY_CONTRACT = REPO / "contracts" / "vaults" / "BridgeRecoveryLedger.sol"
DIRECT_BINDING_INTERFACE = REPO / "contracts" / "interfaces" / "IDirectVenueFamilyBinding.sol"
DIRECT_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "DirectVenueFamilyFactory.sol"
DIRECT_BINDING_CONTRACT = REPO / "contracts" / "vaults" / "DirectVenueFamilyBinding.sol"
SYNC_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "SynchronousTerminal4626Factory.sol"
SYNC_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "SynchronousTerminal4626.sol"
SCHEDULED_INTERFACE = REPO / "contracts" / "interfaces" / "IScheduledOneShot4626.sol"
SCHEDULED_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "ScheduledOneShot4626Factory.sol"
SCHEDULED_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "ScheduledOneShot4626.sol"
STREAMING_INTERFACE = REPO / "contracts" / "interfaces" / "IStreamingClaim4626.sol"
STREAMING_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "StreamingClaim4626Factory.sol"
STREAMING_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "StreamingClaim4626.sol"
AUCTION_INTERFACE = REPO / "contracts" / "interfaces" / "IAuctionStreaming4626.sol"
AUCTION_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "AuctionStreaming4626Factory.sol"
AUCTION_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "AuctionStreaming4626.sol"
INTERMEDIATE_INTERFACE = REPO / "contracts" / "interfaces" / "IIntermediateSettlement4626.sol"
INTERMEDIATE_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "IntermediateSettlement4626Factory.sol"
INTERMEDIATE_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "IntermediateSettlement4626.sol"
CANCELLABLE_INTERFACE = REPO / "contracts" / "interfaces" / "ICancellableStreaming4626.sol"
CANCELLABLE_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "CancellableStreaming4626Factory.sol"
CANCELLABLE_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "CancellableStreaming4626.sol"
PUSH_INTERFACE = REPO / "contracts" / "interfaces" / "IPushStreaming4626.sol"
PUSH_FACTORY_CONTRACT = REPO / "contracts" / "vaults" / "PushStreaming4626Factory.sol"
PUSH_TERMINAL_CONTRACT = REPO / "contracts" / "vaults" / "PushStreaming4626.sol"
DESCRIPTOR_INTERFACE = REPO / "contracts" / "interfaces" / "IAsyncAdapterDescriptor.sol"
DORMANT_DEFINITION_SURFACES = {
    "script/DeployFullSystem.s.sol": {
        "BridgeRecoveryLedger mutation surface",
    },
    "contracts/CuratorVaultFactory.sol": {
        "IBridgeRecoveryLedger.initialize",
    },
    "contracts/vaults/CuratorBondEscrow.sol": {
        "IBridgeRecoveryLedger.recordBridgeOwnershipChange",
        "IBridgeRecoveryLedger.recordBridgeDebit",
    },
    str(DIRECT_FACTORY_CONTRACT.relative_to(REPO)): {
        "DirectVenueFamilyBinding construction surface"
    },
    str(SYNC_FACTORY_CONTRACT.relative_to(REPO)): {
        "SynchronousTerminal4626 construction surface"
    },
    str(SCHEDULED_FACTORY_CONTRACT.relative_to(REPO)): {
        "ScheduledOneShot4626 construction surface"
    },
    str(SCHEDULED_TERMINAL_CONTRACT.relative_to(REPO)): {
        "AsyncExitLedger mutation surface",
        "IAsyncExitLedger.open",
        "IAsyncExitLedger.recordTerminalReceipt",
        "IAsyncExitLedger.settle",
    },
    str(STREAMING_FACTORY_CONTRACT.relative_to(REPO)): {
        "StreamingClaim4626 construction surface"
    },
    str(STREAMING_TERMINAL_CONTRACT.relative_to(REPO)): {
        "AsyncExitLedger mutation surface",
        "IAsyncExitLedger.open",
        "IAsyncExitLedger.recordTerminalReceipt",
        "IAsyncExitLedger.settle",
    },
    str(AUCTION_FACTORY_CONTRACT.relative_to(REPO)): {
        "AuctionStreaming4626 construction surface"
    },
    str(AUCTION_TERMINAL_CONTRACT.relative_to(REPO)): {
        "AsyncExitLedger mutation surface",
        "IAsyncExitLedger.open",
        "IAsyncExitLedger.recordTerminalReceipt",
        "IAsyncExitLedger.settle",
        "IAsyncExitLedger.rekick",
    },
    str(INTERMEDIATE_FACTORY_CONTRACT.relative_to(REPO)): {
        "IntermediateSettlement4626 construction surface"
    },
    str(INTERMEDIATE_TERMINAL_CONTRACT.relative_to(REPO)): {
        "AsyncExitLedger mutation surface",
        "IAsyncExitLedger.open",
        "IAsyncExitLedger.recordIntermediateReceipt",
        "IAsyncExitLedger.recordIntermediateConversion",
        "IAsyncExitLedger.settle",
    },
    str(CANCELLABLE_FACTORY_CONTRACT.relative_to(REPO)): {
        "CancellableStreaming4626 construction surface"
    },
    str(CANCELLABLE_TERMINAL_CONTRACT.relative_to(REPO)): {
        "AsyncExitLedger mutation surface",
        "IAsyncExitLedger.open",
        "IAsyncExitLedger.recordTerminalReceipt",
        "IAsyncExitLedger.settle",
        "IAsyncExitLedger.cancel",
    },
    str(PUSH_FACTORY_CONTRACT.relative_to(REPO)): {
        "PushStreaming4626 construction surface"
    },
    str(PUSH_TERMINAL_CONTRACT.relative_to(REPO)): {
        "AsyncExitLedger mutation surface",
        "IAsyncExitLedger.open",
        "IAsyncExitLedger.recordTerminalReceipt",
        "IAsyncExitLedger.settle",
    },
}

BO1_CALLS = {
    "contracts/CuratorVaultFactory.sol": {
        "IBridgeRecoveryLedger.initialize": (
            "createCuratorVault", r"\bIBridgeRecoveryLedger\s*\(\s*recoveryLedger\s*\)\s*\.\s*initialize\s*\(", 1,
            "typed cast call",
        ),
    },
    "contracts/vaults/CuratorBondEscrow.sol": {
        "IBridgeRecoveryLedger.recordBridgeOwnershipChange": (
            "_recordBridgeOwnershipChange", r"\bledger\s*\.\s*recordBridgeOwnershipChange\s*\(", 1,
            "member call",
        ),
        "IBridgeRecoveryLedger.recordBridgeDebit": (
            "debitBridgeForLenderYield", r"\bbridgeRecoveryLedger\s*\.\s*recordBridgeDebit\s*\(", 2,
            "member call",
        ),
    },
}

EXACT_DORMANT_METHODS = {
    "recordConvertedReward": "CuratorCarryLedger.recordConvertedReward",
    "recordPaidLenderYield": "SacrificeLedger.recordPaidLenderYield",
    "consumePaidLenderYield": "SacrificeLedger.consumePaidLenderYield",
    # These source-accounting names are deliberately distinctive. Treating
    # them receiver-independently also catches mapped receivers and local
    # ABI-compatible duplicate interfaces that erase the canonical type name.
    "recordCredit": "IPairedRevenueCreditLedger.recordCredit",
    "consumeCredit": "IPairedRevenueCreditLedger.consumeCredit",
    "recordBridgeOwnershipChange": "IBridgeRecoveryLedger.recordBridgeOwnershipChange",
    "recordBridgeDebit": "IBridgeRecoveryLedger.recordBridgeDebit",
    "recordBridgeRecoveryFunding": "IBridgeRecoveryLedger.recordBridgeRecoveryFunding",
    "recordSourceBridgeRecoveryFunding": "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding",
}

ASYNC_TYPES = ("IAsyncExitLedger", "AsyncExitLedger")
LIABILITY_TYPES = ("ICuratorYieldLiabilityLedger", "CuratorYieldLiabilityLedger")
PENDING_TYPES = ("PendingUserYieldLedger",)
KEEPER_TYPES = ("IKeeperExecutionReserveLedger", "KeeperExecutionReserveLedger")
WORK_ROOT_TYPES = ("IKeeperWorkRootLedger", "KeeperWorkRootLedger")
CREDIT_TYPES = ("IPairedRevenueCreditLedger", "PairedRevenueCreditLedger")
ALLOCATION_TYPES = ("ILenderYieldAllocationLedger", "LenderYieldAllocationLedger")
POSITION_TYPES = ("IPositionCarryExposureLedger", "PositionCarryExposureLedger")
RECOVERY_TYPES = ("IBridgeRecoveryLedger", "BridgeRecoveryLedger")
DIRECT_FACTORY_TYPES = ("DirectVenueFamilyFactory",)
DIRECT_BINDING_TYPES = ("DirectVenueFamilyBinding",)
SYNC_FACTORY_TYPES = ("SynchronousTerminal4626Factory",)
SYNC_TERMINAL_TYPES = ("SynchronousTerminal4626",)
SCHEDULED_INTERFACE_TYPES = ("IScheduledOneShot4626", "ScheduledOneShot4626")
SCHEDULED_FACTORY_TYPES = ("ScheduledOneShot4626Factory",)
SCHEDULED_TERMINAL_TYPES = ("ScheduledOneShot4626",)
STREAMING_INTERFACE_TYPES = ("IStreamingClaim4626", "StreamingClaim4626")
STREAMING_FACTORY_TYPES = ("StreamingClaim4626Factory",)
STREAMING_TERMINAL_TYPES = ("StreamingClaim4626",)
AUCTION_INTERFACE_TYPES = ("IAuctionStreaming4626", "AuctionStreaming4626")
AUCTION_FACTORY_TYPES = ("AuctionStreaming4626Factory",)
AUCTION_TERMINAL_TYPES = ("AuctionStreaming4626",)
INTERMEDIATE_INTERFACE_TYPES = ("IIntermediateSettlement4626", "IntermediateSettlement4626")
INTERMEDIATE_FACTORY_TYPES = ("IntermediateSettlement4626Factory",)
INTERMEDIATE_TERMINAL_TYPES = ("IntermediateSettlement4626",)
CANCELLABLE_INTERFACE_TYPES = ("ICancellableStreaming4626", "CancellableStreaming4626")
CANCELLABLE_FACTORY_TYPES = ("CancellableStreaming4626Factory",)
CANCELLABLE_TERMINAL_TYPES = ("CancellableStreaming4626",)
PUSH_INTERFACE_TYPES = ("IPushStreaming4626", "PushStreaming4626")
PUSH_FACTORY_TYPES = ("PushStreaming4626Factory",)
PUSH_TERMINAL_TYPES = ("PushStreaming4626",)
DESCRIPTOR_TYPES = ("IAsyncAdapterDescriptor", "AsyncAdapterDescriptor")
KNOWN_SELECTOR_TYPES = (
    "CuratorRateIndex",
    "CuratorCarryLedger",
    "ICuratorCarryLedger",
    "SacrificeLedger",
    "ISacrificeLedger",
    *ASYNC_TYPES,
    *LIABILITY_TYPES,
    *PENDING_TYPES,
    *KEEPER_TYPES,
    *WORK_ROOT_TYPES,
    *CREDIT_TYPES,
    *ALLOCATION_TYPES,
    *POSITION_TYPES,
    *RECOVERY_TYPES,
    *DIRECT_FACTORY_TYPES,
    *DIRECT_BINDING_TYPES,
    *SYNC_FACTORY_TYPES,
    *SYNC_TERMINAL_TYPES,
    *SCHEDULED_INTERFACE_TYPES,
    *SCHEDULED_FACTORY_TYPES,
    *SCHEDULED_TERMINAL_TYPES,
    *STREAMING_INTERFACE_TYPES,
    *STREAMING_FACTORY_TYPES,
    *STREAMING_TERMINAL_TYPES,
    *AUCTION_INTERFACE_TYPES,
    *AUCTION_FACTORY_TYPES,
    *AUCTION_TERMINAL_TYPES,
    *INTERMEDIATE_INTERFACE_TYPES,
    *INTERMEDIATE_FACTORY_TYPES,
    *INTERMEDIATE_TERMINAL_TYPES,
    *CANCELLABLE_INTERFACE_TYPES,
    *CANCELLABLE_FACTORY_TYPES,
    *CANCELLABLE_TERMINAL_TYPES,
    *PUSH_INTERFACE_TYPES,
    *PUSH_FACTORY_TYPES,
    *PUSH_TERMINAL_TYPES,
    *DESCRIPTOR_TYPES,
)
IDENT = r"[A-Za-z_$][A-Za-z0-9_$]*"


@dataclass(frozen=True)
class Violation:
    file: str
    line: int
    surface: str
    shape: str


def strip_comments_and_strings(src: str) -> str:
    """Blank comments and quoted strings while preserving offsets and lines."""
    out: list[str] = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join("\n" if ch == "\n" else " " for ch in src[i:j]))
            i = j
        elif c in "\"'":
            quote, j = c, i + 1
            while j < n:
                if src[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if src[j] == quote:
                    j += 1
                    break
                j += 1
            out.append("".join("\n" if ch == "\n" else " " for ch in src[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def strip_comments_preserve_strings(src: str) -> str:
    """Blank comments while retaining literal signatures and line offsets."""
    out: list[str] = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join("\n" if ch == "\n" else " " for ch in src[i:j]))
            i = j
        elif c in "\"'":
            quote, j = c, i + 1
            while j < n:
                if src[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if src[j] == quote:
                    j += 1
                    break
                j += 1
            out.append(src[i:j])
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def line_of(src: str, offset: int) -> int:
    return src.count("\n", 0, offset) + 1


def matching_paren(src: str, opening: int) -> int:
    """Return the matching close parenthesis, or -1 for malformed source."""
    depth = 0
    for offset in range(opening, len(src)):
        if src[offset] == "(":
            depth += 1
        elif src[offset] == ")":
            depth -= 1
            if depth == 0:
                return offset
    return -1


def matching_delimiter(src: str, opening: int, left: str, right: str) -> int:
    """Return a matching delimiter offset in already stripped Solidity source."""
    depth = 0
    for offset in range(opening, len(src)):
        if src[offset] == left:
            depth += 1
        elif src[offset] == right:
            depth -= 1
            if depth == 0:
                return offset
    return -1


def bo1_approved_lines(src_raw: str, rel: str) -> tuple[dict[str, set[int]], list[Violation]]:
    """Pin each BO1 exemption to its receiver, function body, and call count."""
    specs = BO1_CALLS.get(rel, {})
    if not specs:
        return {}, []
    src = strip_comments_and_strings(src_raw)
    approved: dict[str, set[int]] = {}
    violations: list[Violation] = []
    for surface, (function_name, expected_pattern, expected_count, _) in specs.items():
        method_name = surface.rsplit(".", 1)[1]
        # initialize is common to many ledgers; inspect only typed recovery
        # calls, while the distinctive journal methods are receiver-agnostic.
        all_pattern = (
            r"\bIBridgeRecoveryLedger\s*\([^;{}]*\)\s*\.\s*initialize\s*\("
            if method_name == "initialize"
            else rf"\.\s*{re.escape(method_name)}\s*\("
        )
        candidates = list(re.finditer(all_pattern, src))
        approved_matches = list(re.finditer(expected_pattern, src))
        function_matches = list(re.finditer(rf"\bfunction\s+{re.escape(function_name)}\s*\(", src))
        body: tuple[int, int] | None = None
        if len(function_matches) == 1:
            header_end = matching_paren(src, src.index("(", function_matches[0].start()))
            if header_end >= 0:
                opening = src.find("{", header_end)
                semicolon = src.find(";", header_end)
                if opening >= 0 and (semicolon < 0 or opening < semicolon):
                    closing = matching_delimiter(src, opening, "{", "}")
                    if closing >= 0:
                        body = (opening, closing)
        valid = (
            body is not None
            and len(candidates) == expected_count
            and len(approved_matches) == expected_count
            and all(body[0] < match.start() < body[1] for match in approved_matches)
        )
        if valid:
            approved[surface] = {line_of(src, match.start()) for match in approved_matches}
        else:
            line = line_of(src, candidates[0].start()) if candidates else 1
            violations.append(Violation(rel, line, surface, "BO1 callsite/count drift"))
    return approved, violations


def interface_mutators(interface_src: str, interface_name: str) -> set[str]:
    """Derive the mutation surface from canonical interface declarations."""
    src = strip_comments_and_strings(interface_src)
    mutators: set[str] = set()
    for match in re.finditer(rf"\bfunction\s+({IDENT})\s*\(", src):
        end = src.find(";", match.end())
        if end < 0:
            raise ValueError(f"unterminated {interface_name} function declaration")
        declaration = src[match.start():end]
        if not re.search(r"\b(?:view|pure)\b", declaration):
            mutators.add(match.group(1))
    if not mutators:
        raise ValueError(f"{interface_name} mutation surface is empty or unreadable")
    return mutators


def concrete_mutators(contract_src: str, contract_name: str) -> set[str]:
    """Derive public/external state-changing methods from a concrete contract."""
    src = strip_comments_and_strings(contract_src)
    mutators: set[str] = set()
    for match in re.finditer(rf"\bfunction\s+({IDENT})\s*\(", src):
        semi = src.find(";", match.end())
        body = src.find("{", match.end())
        ends = [offset for offset in (semi, body) if offset >= 0]
        if not ends:
            raise ValueError(f"unterminated {contract_name} function declaration")
        declaration = src[match.start():min(ends)]
        if not re.search(r"\b(?:public|external)\b", declaration):
            continue
        if not re.search(r"\b(?:view|pure)\b", declaration):
            mutators.add(match.group(1))
    if not mutators:
        raise ValueError(f"{contract_name} mutation surface is empty or unreadable")
    return mutators


def split_top_level(src: str, separator: str) -> list[str]:
    """Split a Solidity list without splitting nested tuples or arrays."""
    parts: list[str] = []
    start = 0
    parens = brackets = 0
    for offset, char in enumerate(src):
        if char == "(":
            parens += 1
        elif char == ")":
            parens -= 1
        elif char == "[":
            brackets += 1
        elif char == "]":
            brackets -= 1
        elif char == separator and parens == 0 and brackets == 0:
            parts.append(src[start:offset])
            start = offset + 1
    parts.append(src[start:])
    return parts


def struct_fields(sources: tuple[str, ...]) -> dict[str, list[str]]:
    """Collect source-level struct field types for ABI tuple canonicalization."""
    structs: dict[str, list[str]] = {}
    for raw in sources:
        src = strip_comments_and_strings(raw)
        for match in re.finditer(rf"\bstruct\s+({IDENT})\s*\{{", src):
            close = src.find("}", match.end())
            if close < 0:
                raise ValueError(f"unterminated struct {match.group(1)}")
            fields = [part.strip() for part in split_top_level(src[match.end():close], ";") if part.strip()]
            structs[match.group(1)] = fields
    return structs


def enum_names(sources: tuple[str, ...]) -> set[str]:
    """Collect enum names; external ABI encodes every enum as uint8."""
    names: set[str] = set()
    for raw in sources:
        src = strip_comments_and_strings(raw)
        names.update(match.group(1) for match in re.finditer(rf"\benum\s+({IDENT})\s*\{{", src))
    return names


def source_parameter_type(declaration: str) -> str:
    """Remove a parameter name/location while retaining its Solidity type."""
    cleaned = re.sub(r"\b(?:calldata|memory|storage)\b", " ", declaration)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    tokens = cleaned.split(" ")
    if len(tokens) > 1 and re.fullmatch(IDENT, tokens[-1]):
        tokens.pop()
    return " ".join(tokens)


def canonical_abi_type(
    source_type: str,
    structs: dict[str, list[str]],
    enums: set[str],
    active: set[str] | None = None,
) -> str:
    """Canonicalize the subset of Solidity ABI types used by dormant ledgers."""
    source_type = re.sub(r"\s+", " ", source_type.strip())
    if source_type.startswith("address payable"):
        source_type = "address" + source_type[len("address payable"):]
    array_match = re.search(r"((?:\[[0-9]*\])*)$", source_type)
    suffix = array_match.group(1) if array_match else ""
    base = source_type[: len(source_type) - len(suffix)] if suffix else source_type
    short = base.rsplit(".", 1)[-1]
    if short in enums:
        return "uint8" + suffix
    if base == "uint":
        return "uint256" + suffix
    if base == "int":
        return "int256" + suffix
    if short not in structs:
        return base + suffix
    active = set() if active is None else set(active)
    if short in active:
        raise ValueError(f"recursive ABI struct {short}")
    active.add(short)
    fields = (
        canonical_abi_type(source_parameter_type(field), structs, enums, active)
        for field in structs[short]
    )
    return "(" + ",".join(fields) + ")" + suffix


def mutator_signatures(
    contract_src: str,
    mutation_names: set[str],
    supporting_sources: tuple[str, ...] = (),
) -> dict[str, str]:
    """Derive exact canonical ABI signatures for the selected mutators."""
    src = strip_comments_and_strings(contract_src)
    sources = (contract_src, *supporting_sources)
    structs = struct_fields(sources)
    enums = enum_names(sources)
    signatures: dict[str, str] = {}
    for match in re.finditer(rf"\bfunction\s+({IDENT})\s*(\()", src):
        name = match.group(1)
        if name not in mutation_names:
            continue
        close = matching_paren(src, match.start(2))
        if close < 0:
            raise ValueError(f"unterminated function parameters for {name}")
        params = [
            canonical_abi_type(source_parameter_type(declaration), structs, enums)
            for declaration in split_top_level(src[match.start(2) + 1:close], ",")
            if declaration.strip()
        ]
        signatures[f"{name}({','.join(params)})"] = name
    missing = mutation_names - set(signatures.values())
    if missing:
        raise ValueError(f"missing ABI signatures for mutators: {sorted(missing)}")
    return signatures


def imported_type_aliases(src_raw: str) -> dict[str, set[str]]:
    """Return canonical Solidity type spellings, import aliases, and inherited local interfaces."""
    src = strip_comments_preserve_strings(src_raw)
    structural_src = strip_comments_and_strings(src_raw)
    aliases = {name: {name} for name in KNOWN_SELECTOR_TYPES}

    for match in re.finditer(r"\bimport\s*\{([^}]*)\}\s*from\b", src, re.S):
        for item in match.group(1).split(","):
            named = re.fullmatch(rf"\s*({IDENT})(?:\s+as\s+({IDENT}))?\s*", item)
            if not named:
                continue
            canonical, alias = named.group(1), named.group(2)
            if canonical in aliases and alias:
                aliases[canonical].add(alias)

    namespace_patterns = (
        r"\bimport\s*\*\s+as\s+(" + IDENT + r")\s+from\b",
        r"\bimport\s*[\"'][^\"']+[\"']\s+as\s+(" + IDENT + r")\s*;",
    )
    for pattern in namespace_patterns:
        for match in re.finditer(pattern, src):
            namespace = match.group(1)
            for canonical in aliases:
                aliases[canonical].add(f"{namespace}.{canonical}")

    # A local interface may preserve a dormant surface under a new type name.
    # Resolve inheritance transitively so `interface B is A {}` cannot hide a
    # typed call when `A` itself inherits a canonical or imported dormant type.
    declarations: list[tuple[str, list[str]]] = []
    for match in re.finditer(
        rf"\b(?:interface|contract|abstract\s+contract)\s+({IDENT})\s+is\s+([^{{;]+)\{{",
        structural_src,
    ):
        child = match.group(1)
        bases = [base.strip() for base in split_top_level(match.group(2), ",")]
        declarations.append((child, bases))

    changed = True
    while changed:
        changed = False
        for child, bases in declarations:
            for canonical, spellings in aliases.items():
                if child not in spellings and any(base in spellings for base in bases):
                    spellings.add(child)
                    changed = True

    return aliases


def local_abi_compatible_types(
    src_raw: str,
    low_level_signatures: dict[str, str],
) -> dict[str, dict[str, set[str]]]:
    """Map local interfaces to only their exact dormant ABI-compatible methods."""
    src = strip_comments_and_strings(src_raw)
    if not re.search(rf"\binterface\s+{IDENT}\b", src):
        return {}
    canonical_sources = tuple(
        path.read_text(encoding="utf-8")
        for path in (
            ASYNC_INTERFACE,
            LIABILITY_INTERFACE,
            PENDING_CONTRACT,
            CARRY_INTERFACE,
            KEEPER_INTERFACE,
            WORK_ROOT_INTERFACE,
            CREDIT_INTERFACE,
            ALLOCATION_INTERFACE,
            POSITION_INTERFACE,
            DIRECT_FACTORY_CONTRACT,
            SYNC_FACTORY_CONTRACT,
            SCHEDULED_INTERFACE,
            SCHEDULED_FACTORY_CONTRACT,
            STREAMING_INTERFACE,
            STREAMING_FACTORY_CONTRACT,
            AUCTION_INTERFACE,
            AUCTION_FACTORY_CONTRACT,
            INTERMEDIATE_INTERFACE,
            INTERMEDIATE_FACTORY_CONTRACT,
            CANCELLABLE_INTERFACE,
            CANCELLABLE_FACTORY_CONTRACT,
            PUSH_INTERFACE,
            PUSH_FACTORY_CONTRACT,
            DESCRIPTOR_INTERFACE,
        )
    )
    structs = struct_fields((*canonical_sources, src_raw))
    enums = enum_names((*canonical_sources, src_raw))
    typed_surfaces = {
        "IAsyncExitLedger",
        "ICuratorYieldLiabilityLedger",
        "PendingUserYieldLedger",
        "IKeeperExecutionReserveLedger",
        "IKeeperWorkRootLedger",
        "IPairedRevenueCreditLedger",
        "ILenderYieldAllocationLedger",
        "IPositionCarryExposureLedger",
        "DirectVenueFamilyFactory",
        "SynchronousTerminal4626Factory",
        "IScheduledOneShot4626",
        "IStreamingClaim4626",
        "StreamingClaim4626Factory",
        "IAuctionStreaming4626",
        "AuctionStreaming4626Factory",
        "IIntermediateSettlement4626",
        "IntermediateSettlement4626Factory",
        "ICancellableStreaming4626",
        "CancellableStreaming4626Factory",
        "IPushStreaming4626",
        "PushStreaming4626Factory",
        "ScheduledOneShot4626Factory",
        "IStreamingClaim4626",
        "StreamingClaim4626Factory",
        "IAsyncAdapterDescriptor",
    }
    compatible: dict[str, dict[str, set[str]]] = {
        surface: {} for surface in typed_surfaces
    }
    declarations: list[tuple[str, list[str]]] = []

    for match in re.finditer(
        rf"\binterface\s+({IDENT})(?:\s+is\s+([^{{;]+))?\s*\{{",
        src,
    ):
        local_type = match.group(1)
        bases = (
            [base.strip() for base in split_top_level(match.group(2), ",")]
            if match.group(2)
            else []
        )
        declarations.append((local_type, bases))
        body_end = matching_delimiter(src, match.end() - 1, "{", "}")
        if body_end < 0:
            raise ValueError(f"unterminated local interface {local_type}")
        body = src[match.end():body_end]
        for method in re.finditer(rf"\bfunction\s+({IDENT})\s*(\()", body):
            close = matching_paren(body, method.start(2))
            if close < 0:
                raise ValueError(f"unterminated local interface method {method.group(1)}")
            params = [
                canonical_abi_type(source_parameter_type(part), structs, enums)
                for part in split_top_level(body[method.start(2) + 1:close], ",")
                if part.strip()
            ]
            signature = f"{method.group(1)}({','.join(params)})"
            canonical = low_level_signatures.get(signature)
            if canonical is None:
                continue
            surface, canonical_method = canonical.rsplit(".", 1)
            if surface in typed_surfaces and canonical_method not in EXACT_DORMANT_METHODS:
                compatible[surface].setdefault(local_type, set()).add(canonical_method)

    # Preserve exact-method knowledge through local interface inheritance. A
    # child gets only the ABI-compatible methods its local parents established.
    changed = True
    while changed:
        changed = False
        for child, bases in declarations:
            for surface in typed_surfaces:
                inherited = set().union(
                    *(compatible[surface].get(base, set()) for base in bases)
                )
                if inherited - compatible[surface].get(child, set()):
                    compatible[surface].setdefault(child, set()).update(inherited)
                    changed = True

    return compatible


def indexed_receiver_offsets(src: str, variable: str, method_names: str) -> list[tuple[int, str]]:
    """Find ``mappingVar[key]...method(`` calls with balanced index expressions."""
    found: list[tuple[int, str]] = []
    for match in re.finditer(rf"\b{re.escape(variable)}\b", src):
        cursor = match.end()
        while cursor < len(src) and src[cursor].isspace():
            cursor += 1
        indexed = False
        while cursor < len(src) and src[cursor] == "[":
            close = matching_delimiter(src, cursor, "[", "]")
            if close < 0:
                break
            indexed = True
            cursor = close + 1
            while cursor < len(src) and src[cursor].isspace():
                cursor += 1
        if not indexed:
            continue
        member = re.match(rf"\.\s*({method_names})\s*\(", src[cursor:])
        if member:
            found.append((match.start(), member.group(1)))
    return found


def returned_receiver_offsets(src: str, function_name: str, method_names: str) -> list[tuple[int, str]]:
    """Find ``getter(args).method(`` calls using balanced call arguments."""
    found: list[tuple[int, str]] = []
    for match in re.finditer(rf"\b{re.escape(function_name)}\s*(\()", src):
        close = matching_paren(src, match.start(1))
        if close < 0:
            continue
        member = re.match(rf"\s*\.\s*({method_names})\s*\(", src[close + 1:])
        if member:
            found.append((match.start(), member.group(1)))
    return found


def collect_from_source(
    src_raw: str,
    rel: str,
    async_mutation_names: set[str],
    liability_mutation_names: set[str],
    pending_mutation_names: set[str],
    keeper_mutation_names: set[str],
    credit_mutation_names: set[str],
    descriptor_consumption_names: set[str],
    low_level_signatures: dict[str, str],
) -> list[Violation]:
    src = strip_comments_and_strings(src_raw)
    type_aliases = imported_type_aliases(src_raw)
    local_compatible = local_abi_compatible_types(src_raw, low_level_signatures)
    found: dict[tuple[int, str, str], Violation] = {}

    def add(offset: int, surface: str, shape: str) -> None:
        violation = Violation(rel, line_of(src, offset), surface, shape)
        found[(violation.line, surface, shape)] = violation

    # These names are treated as reserved dormant endpoints. A member invocation
    # is an activation regardless of receiver, so a future production name
    # collision fails closed and requires an explicit detector review.
    exact_names = "|".join(map(re.escape, sorted(EXACT_DORMANT_METHODS)))
    for match in re.finditer(rf"\.\s*({exact_names})\s*\(", src):
        name = match.group(1)
        add(match.start(), EXACT_DORMANT_METHODS[name], "member call")
    for match in re.finditer(
        rf"\.\s*({exact_names})\b(?!\s*\()(?!\s*\.\s*selector\b)", src
    ):
        add(match.start(), EXACT_DORMANT_METHODS[match.group(1)], "function reference")

    typed_groups = (
        ("IAsyncExitLedger", ASYNC_TYPES, async_mutation_names),
        ("ICuratorYieldLiabilityLedger", LIABILITY_TYPES, liability_mutation_names),
        ("PendingUserYieldLedger", PENDING_TYPES, pending_mutation_names),
        ("IKeeperExecutionReserveLedger", KEEPER_TYPES, keeper_mutation_names),
        (
            "IKeeperWorkRootLedger",
            WORK_ROOT_TYPES,
            {
                surface.rsplit(".", 1)[1]
                for surface in low_level_signatures.values()
                if surface.startswith("IKeeperWorkRootLedger.")
            },
        ),
        ("IPairedRevenueCreditLedger", CREDIT_TYPES, credit_mutation_names),
        (
            "ILenderYieldAllocationLedger",
            ALLOCATION_TYPES,
            {
                surface.rsplit(".", 1)[1]
                for surface in low_level_signatures.values()
                if surface.startswith("ILenderYieldAllocationLedger.")
            },
        ),
        (
            "IPositionCarryExposureLedger",
            POSITION_TYPES,
            {
                surface.rsplit(".", 1)[1]
                for surface in low_level_signatures.values()
                if surface.startswith("IPositionCarryExposureLedger.")
            },
        ),
        ("IBridgeRecoveryLedger", RECOVERY_TYPES, {"initialize"}),
        (
            "DirectVenueFamilyFactory",
            DIRECT_FACTORY_TYPES,
            {
                surface.rsplit(".", 1)[1]
                for surface in low_level_signatures.values()
                if surface.startswith("DirectVenueFamilyFactory.")
            },
        ),
        (
            "SynchronousTerminal4626Factory",
            SYNC_FACTORY_TYPES,
            {"createTerminal"},
        ),
        (
            "IScheduledOneShot4626",
            SCHEDULED_INTERFACE_TYPES,
            {
                surface.rsplit(".", 1)[1]
                for surface in low_level_signatures.values()
                if surface.startswith("IScheduledOneShot4626.")
            },
        ),
        (
            "ScheduledOneShot4626Factory",
            SCHEDULED_FACTORY_TYPES,
            {"createTerminal"},
        ),
        (
            "IStreamingClaim4626",
            STREAMING_INTERFACE_TYPES,
            {"requestExit", "progressExit"},
        ),
        (
            "StreamingClaim4626Factory",
            STREAMING_FACTORY_TYPES,
            {"createTerminal"},
        ),
        (
            "IAuctionStreaming4626",
            AUCTION_INTERFACE_TYPES,
            {"startExit", "checkpointExit", "rekickExit"},
        ),
        (
            "AuctionStreaming4626Factory",
            AUCTION_FACTORY_TYPES,
            {"createTerminal"},
        ),
        (
            "IIntermediateSettlement4626",
            INTERMEDIATE_INTERFACE_TYPES,
            {"requestExit", "claimIntermediate", "convertIntermediate"},
        ),
        (
            "IntermediateSettlement4626Factory",
            INTERMEDIATE_FACTORY_TYPES,
            {"createTerminal"},
        ),
        (
            "ICancellableStreaming4626",
            CANCELLABLE_INTERFACE_TYPES,
            {"requestExit", "progressExit", "cancelExit"},
        ),
        (
            "CancellableStreaming4626Factory",
            CANCELLABLE_FACTORY_TYPES,
            {"createTerminal"},
        ),
        (
            "IPushStreaming4626",
            PUSH_INTERFACE_TYPES,
            {"requestExit", "checkpointExit"},
        ),
        (
            "PushStreaming4626Factory",
            PUSH_FACTORY_TYPES,
            {"createTerminal"},
        ),
        ("IAsyncAdapterDescriptor", DESCRIPTOR_TYPES, descriptor_consumption_names),
    )
    for surface_type, canonical_types, mutation_names in typed_groups:
        spelling_methods: dict[str, set[str]] = {
            spelling: set(mutation_names)
            for spelling in set().union(*(type_aliases[name] for name in canonical_types))
        }
        for spelling, exact_methods in local_compatible.get(surface_type, {}).items():
            spelling_methods.setdefault(spelling, set()).update(exact_methods & mutation_names)

        # Group spellings with the same allowed method set. Canonical/imported/
        # inherited types expose the whole dormant surface; local ABI-compatible
        # interfaces expose only each exactly matching declaration.
        method_groups: dict[frozenset[str], set[str]] = {}
        for spelling, methods in spelling_methods.items():
            if methods:
                method_groups.setdefault(frozenset(methods), set()).add(spelling)

        for allowed_methods, spellings in method_groups.items():
            names = "|".join(map(re.escape, sorted(allowed_methods)))
            typed_type = "|".join(
                map(re.escape, sorted(spellings, key=len, reverse=True))
            )

            # Explicit casts: ILedger(target).mutate(...). Find the balanced
            # cast close so nested target expressions do not cross a statement.
            for cast in re.finditer(rf"\b(?:{typed_type})\s*(\()", src):
                close = matching_paren(src, cast.start(1))
                if close < 0:
                    continue
                member = re.match(rf"\s*\.\s*({names})\s*\(", src[close + 1:])
                if member:
                    add(cast.start(), f"{surface_type}.{member.group(1)}", "typed cast call")

            # Direct typed receivers: ILedger ledger = ...; ledger.mutate(...).
            typed_vars = {
                match.group(1)
                for match in re.finditer(
                    rf"\b(?:{typed_type})\s+"
                    rf"(?:(?:memory|storage|calldata|public|private|internal|immutable|constant)\s+)*"
                    rf"({IDENT})\b",
                    src,
                )
            }
            for var in typed_vars:
                for match in re.finditer(rf"\b{re.escape(var)}\s*\.\s*({names})\s*\(", src):
                    add(match.start(), f"{surface_type}.{match.group(1)}", "typed variable call")
                for match in re.finditer(
                    rf"\b{re.escape(var)}\s*\.\s*({names})\b(?!\s*\()(?!\s*\.\s*selector\b)", src
                ):
                    add(match.start(), f"{surface_type}.{match.group(1)}", "typed function reference")

            # A typed mapping value remains a typed receiver after indexing.
            mapped_vars = {
                match.group(1)
                for match in re.finditer(
                    rf"\bmapping\s*\([^;{{}}]*=>\s*(?:{typed_type})\s*\)\s*"
                    rf"(?:(?:public|private|internal)\s+)*({IDENT})\b",
                    src,
                )
            }
            for var in mapped_vars:
                for offset, method in indexed_receiver_offsets(src, var, names):
                    if method not in EXACT_DORMANT_METHODS:
                        add(offset, f"{surface_type}.{method}", "typed mapping call")

            # A declared function/getter returning a dormant interface remains
            # typed when its result is immediately invoked.
            returned_functions: set[str] = set()
            for declaration in re.finditer(rf"\bfunction\s+({IDENT})\s*(\()", src):
                params_end = matching_paren(src, declaration.start(2))
                if params_end < 0:
                    continue
                semi = src.find(";", params_end)
                body = src.find("{", params_end)
                ends = [offset for offset in (semi, body) if offset >= 0]
                if not ends:
                    continue
                header = src[params_end + 1:min(ends)]
                if re.search(
                    rf"\breturns\s*\(\s*(?:{typed_type})"
                    rf"(?:\s+(?:memory|storage|calldata))?(?:\s+{IDENT})?\s*[,)]",
                    header,
                ):
                    returned_functions.add(declaration.group(1))
            for function_name in returned_functions:
                for offset, method in returned_receiver_offsets(src, function_name, names):
                    if method not in EXACT_DORMANT_METHODS:
                        add(offset, f"{surface_type}.{method}", "typed return call")

            # Typed selectors cover abi.encodeCall and encodeWithSelector while
            # avoiding false positives on unrelated contracts with common names.
            selector_ref = re.compile(
                rf"\b(?:{typed_type})\s*\.\s*({names})\s*(?:\.\s*selector|[,)]|$)", re.M
            )
            for match in selector_ref.finditer(src):
                add(match.start(), f"{surface_type}.{match.group(1)}", "ABI selector reference")

    # Selector/encodeCall references cover low-level dispatch that contains no
    # ordinary `.method(` member call.
    all_surfaces = {
        **EXACT_DORMANT_METHODS,
        **{name: f"IAsyncExitLedger.{name}" for name in async_mutation_names},
    }
    all_names = "|".join(map(re.escape, sorted(all_surfaces)))
    selector_spellings = set().union(*(type_aliases[name] for name in KNOWN_SELECTOR_TYPES))
    selector_types = "|".join(map(re.escape, sorted(selector_spellings, key=len, reverse=True)))
    selector_ref = re.compile(
        rf"\b(?:{selector_types})\s*\.\s*({all_names})\s*(?:\.\s*selector|[,)]|$)", re.M
    )
    for match in selector_ref.finditer(src):
        add(match.start(), all_surfaces[match.group(1)], "ABI selector reference")

    # Named endpoints are unique enough to recognize through a locally declared
    # interface alias as well (for example `IRateSink.syncVault.selector`).
    for match in re.finditer(rf"\.\s*({exact_names})\s*\.\s*selector\b", src):
        add(match.start(), EXACT_DORMANT_METHODS[match.group(1)], "ABI selector reference")

    # Catch the common low-level dispatch form that contains no selector or
    # member reference. Comments are blanked, while strings are deliberately
    # retained only for this targeted abi.encodeWithSignature recognizer.
    signature_src = strip_comments_preserve_strings(src_raw)
    literal_signatures = "|".join(
        map(re.escape, sorted(low_level_signatures, key=len, reverse=True))
    )
    for match in re.finditer(
        rf"\babi\s*\.\s*encodeWithSignature\s*\(\s*([\"'])({literal_signatures})\1",
        signature_src,
    ):
        surface = low_level_signatures[match.group(2)]
        add(match.start(), surface, "ABI signature literal")

    # Resolve a direct string constant passed to encodeWithSignature. This is
    # intentionally lexical rather than a Solidity evaluator; arbitrary
    # runtime string construction is outside the source gate's guarantee.
    signature_constants: dict[str, str] = {}
    for match in re.finditer(
        rf"\bstring\s+(?:constant\s+)?({IDENT})\s*=\s*([\"'])({literal_signatures})\2",
        signature_src,
    ):
        signature_constants[match.group(1)] = match.group(3)
    for constant, signature in signature_constants.items():
        for match in re.finditer(
            rf"\babi\s*\.\s*encodeWithSignature\s*\(\s*{re.escape(constant)}\s*[,)]", signature_src
        ):
            add(match.start(), low_level_signatures[signature], "ABI signature constant")

    # The usual computed-selector form has no typed selector reference.
    for match in re.finditer(
        rf"\bkeccak256\s*\(\s*([\"'])({literal_signatures})\1", signature_src
    ):
        surface = low_level_signatures[match.group(2)]
        add(match.start(), surface, "keccak signature literal")

    # Deployment crosses a ledger's dormant production-wiring boundary even
    # before the first mutation call.
    concrete_ledgers = (
        ("AsyncExitLedger", "AsyncExitLedger mutation surface"),
        ("CuratorYieldLiabilityLedger", "CuratorYieldLiabilityLedger mutation surface"),
        ("PendingUserYieldLedger", "PendingUserYieldLedger mutation surface"),
        ("KeeperExecutionReserveLedger", "KeeperExecutionReserveLedger mutation surface"),
        ("KeeperWorkRootLedger", "KeeperWorkRootLedger mutation surface"),
        ("PairedRevenueCreditLedger", "PairedRevenueCreditLedger mutation surface"),
        ("LenderYieldAllocationLedger", "LenderYieldAllocationLedger mutation surface"),
        ("PositionCarryExposureLedger", "PositionCarryExposureLedger mutation surface"),
        ("BridgeRecoveryLedger", "BridgeRecoveryLedger mutation surface"),
        ("DirectVenueFamilyFactory", "DirectVenueFamilyFactory construction surface"),
        ("DirectVenueFamilyBinding", "DirectVenueFamilyBinding construction surface"),
        ("SynchronousTerminal4626Factory", "SynchronousTerminal4626Factory construction surface"),
        ("SynchronousTerminal4626", "SynchronousTerminal4626 construction surface"),
        ("ScheduledOneShot4626Factory", "ScheduledOneShot4626Factory construction surface"),
        ("ScheduledOneShot4626", "ScheduledOneShot4626 construction surface"),
        ("StreamingClaim4626Factory", "StreamingClaim4626Factory construction surface"),
        ("StreamingClaim4626", "StreamingClaim4626 construction surface"),
        ("AuctionStreaming4626Factory", "AuctionStreaming4626Factory construction surface"),
        ("AuctionStreaming4626", "AuctionStreaming4626 construction surface"),
        ("IntermediateSettlement4626Factory", "IntermediateSettlement4626Factory construction surface"),
        ("IntermediateSettlement4626", "IntermediateSettlement4626 construction surface"),
        ("CancellableStreaming4626Factory", "CancellableStreaming4626Factory construction surface"),
        ("CancellableStreaming4626", "CancellableStreaming4626 construction surface"),
        ("PushStreaming4626Factory", "PushStreaming4626Factory construction surface"),
        ("PushStreaming4626", "PushStreaming4626 construction surface"),
        ("AsyncAdapterDescriptor", "AsyncAdapterDescriptor immutable binding surface"),
    )
    for canonical_type, surface in concrete_ledgers:
        concrete_type = "|".join(
            map(re.escape, sorted(type_aliases[canonical_type], key=len, reverse=True))
        )
        for match in re.finditer(rf"\bnew\s+(?:{concrete_type})\s*\(", src):
            add(match.start(), surface, "production construction")
        for match in re.finditer(
            rf"\btype\s*\(\s*(?:{concrete_type})\s*\)\s*\.\s*creationCode\b", src
        ):
            add(match.start(), surface, "production creation-code reference")

    allowed_surfaces = DORMANT_DEFINITION_SURFACES.get(rel, set())
    bo1_lines, bo1_drift = bo1_approved_lines(src_raw, rel)
    return sorted(
        [
            violation for violation in found.values()
            if violation.surface not in allowed_surfaces
            or (
                violation.surface in BO1_CALLS.get(rel, {})
                and (
                    violation.line not in bo1_lines.get(violation.surface, set())
                    or violation.shape != BO1_CALLS[rel][violation.surface][3]
                )
            )
        ] + bo1_drift,
        key=lambda item: (item.file, item.line, item.surface, item.shape),
    )


def production_files() -> list[tuple[Path, str]]:
    files: list[tuple[Path, str]] = []
    for root in PRODUCTION_ROOTS:
        if not root.exists():
            continue
        for path in root.rglob("*.sol"):
            files.append((path, str(path.relative_to(REPO))))
    return sorted(files, key=lambda item: item[1])


def recovery_custody_offsets(src: str) -> list[int]:
    stripped = strip_comments_and_strings(src)
    return [
        match.start()
        for match in re.finditer(
            r"\b(?:IERC20\w*|payable|receive|fallback|selfdestruct|delegatecall|callcode)\b"
            r"|\.\s*(?:safeTransfer(?:From)?|transfer(?:From)?|approve|call)\s*(?:\{|\()"
            r"|\b(?:call|transfer|selfdestruct)\s*\(",
            stripped,
        )
    ]


def run_gate(
    async_mutation_names: set[str],
    liability_mutation_names: set[str],
    pending_mutation_names: set[str],
    keeper_mutation_names: set[str],
    credit_mutation_names: set[str],
    descriptor_consumption_names: set[str],
    low_level_signatures: dict[str, str],
) -> list[Violation]:
    violations: list[Violation] = []
    for path, rel in production_files():
        violations.extend(
            collect_from_source(
                path.read_text(encoding="utf-8"),
                rel,
                async_mutation_names,
                liability_mutation_names,
                pending_mutation_names,
                keeper_mutation_names,
                credit_mutation_names,
                descriptor_consumption_names,
                low_level_signatures,
            )
        )
    # The BO1 journal is a facts-only satellite. A later payout implementation
    # requires a separate activation review even if it avoids the named API.
    custody_src = RECOVERY_CONTRACT.read_text(encoding="utf-8")
    for offset in recovery_custody_offsets(custody_src):
        violations.append(Violation(
            str(RECOVERY_CONTRACT.relative_to(REPO)),
            custody_src.count("\n", 0, offset) + 1,
            "BridgeRecoveryLedger no-custody bound",
            "asset-moving surface",
        ))
    return violations


def self_test(
    async_mutation_names: set[str],
    liability_mutation_names: set[str],
    pending_mutation_names: set[str],
    keeper_mutation_names: set[str],
    credit_mutation_names: set[str],
    descriptor_consumption_names: set[str],
    low_level_signatures: dict[str, str],
) -> bool:
    source = """\
contract Probe {
    IAsyncExitLedger internal ledger;
    function run(address target, Other queue) external {
        // index.syncVault(address(1), 1, 1, 1);
        string memory ignored = "paid.recordPaidLenderYield(x, false, 1)";
        queue.open();
        carry.recordConvertedReward(address(1), 1, 1, 1);
        paid.recordPaidLenderYield(bytes32(0), false, 1);
        paid.consumePaidLenderYield(address(this), bytes32(0), false, 1);
        IAsyncExitLedger(address(target)).recordTerminalReceipt(1, 2);
        ledger.settle(1);
        bytes memory payload = abi.encodeCall(IAsyncExitLedger.cancel, (1, 0));
        bytes memory raw = abi.encodeWithSignature("recordConvertedReward(address,uint256,uint64,uint64)", address(1), 1, 1, 1);
        AsyncExitLedger deployed = new AsyncExitLedger(address(this));
        bytes memory initCode = type(AsyncExitLedger).creationCode;
        function (uint256) external returns (uint256, uint256) finish = ledger.settle;
    }
}
"""
    violations = collect_from_source(
        source,
        "contracts/Probe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    expected = {
        (7, "CuratorCarryLedger.recordConvertedReward", "member call"),
        (8, "SacrificeLedger.recordPaidLenderYield", "member call"),
        (9, "SacrificeLedger.consumePaidLenderYield", "member call"),
        (10, "IAsyncExitLedger.recordTerminalReceipt", "typed cast call"),
        (11, "IAsyncExitLedger.settle", "typed variable call"),
        (12, "IAsyncExitLedger.cancel", "ABI selector reference"),
        (13, "CuratorCarryLedger.recordConvertedReward", "ABI signature literal"),
        (14, "AsyncExitLedger mutation surface", "production construction"),
        (15, "AsyncExitLedger mutation surface", "production creation-code reference"),
        (16, "IAsyncExitLedger.settle", "typed function reference"),
    }
    actual = {(v.line, v.surface, v.shape) for v in violations}
    if actual != expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL")
        print(f"  expected: {sorted(expected)}")
        print(f"  actual:   {sorted(actual)}")
        return False

    alias_source = """\
import {IAsyncExitLedger as IX, AsyncExitLedger as AX} from "./IAsyncExitLedger.sol";
contract AliasProbe {
    string constant SIG = "settle(uint256)";
    function run(address target) external {
        IX(target).settle(1);
        bytes4 selector = IX.settle.selector;
        AX deployed = new AX(address(this));
        bytes memory raw = abi.encodeWithSignature(SIG, 1);
        bytes4 computed = bytes4(keccak256("settle(uint256)"));
    }
}
"""
    alias_violations = collect_from_source(
        alias_source,
        "contracts/AliasProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    alias_expected = {
        (5, "IAsyncExitLedger.settle", "typed cast call"),
        (6, "IAsyncExitLedger.settle", "ABI selector reference"),
        (7, "AsyncExitLedger mutation surface", "production construction"),
        (8, "IAsyncExitLedger.settle", "ABI signature constant"),
        (9, "IAsyncExitLedger.settle", "keccak signature literal"),
    }
    alias_actual = {(v.line, v.surface, v.shape) for v in alias_violations}
    if alias_actual != alias_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (alias/low-level forms)")
        print(f"  expected: {sorted(alias_expected)}")
        print(f"  actual:   {sorted(alias_actual)}")
        return False

    namespace_source = """\
import * as Carry from "./IAsyncExitLedger.sol";
contract NamespaceProbe {
    function run(address target) external {
        Carry.IAsyncExitLedger(target).settle(1);
        bytes4 selector = Carry.IAsyncExitLedger.settle.selector;
        Carry.AsyncExitLedger deployed = new Carry.AsyncExitLedger(address(this));
    }
}
"""
    namespace_violations = collect_from_source(
        namespace_source,
        "contracts/NamespaceProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    namespace_expected = {
        (4, "IAsyncExitLedger.settle", "typed cast call"),
        (5, "IAsyncExitLedger.settle", "ABI selector reference"),
        (6, "AsyncExitLedger mutation surface", "production construction"),
    }
    namespace_actual = {(v.line, v.surface, v.shape) for v in namespace_violations}
    if namespace_actual != namespace_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (namespace import forms)")
        print(f"  expected: {sorted(namespace_expected)}")
        print(f"  actual:   {sorted(namespace_actual)}")
        return False

    stage5_source = """\
contract Stage5Probe {
    ICuratorYieldLiabilityLedger internal liability;
    PendingUserYieldLedger internal pending;
    function run(address target) external {
        ICuratorYieldLiabilityLedger(target).recordFunding(1, funding, 1);
        liability.recordRecognitions(1, recognitions, 1);
        bytes memory a = abi.encodeCall(ICuratorYieldLiabilityLedger.recordCancellations, (1, cancellations, 1));
        pending.fundLot(bytes32(0), 1, 1, 2);
        PendingUserYieldLedger(target).consumePendingLot(1, 1, bytes32(0));
        bytes4 b = PendingUserYieldLedger.claimMatured.selector;
        CuratorYieldLiabilityLedger liabilityImpl = new CuratorYieldLiabilityLedger();
        bytes memory liabilityCode = type(CuratorYieldLiabilityLedger).creationCode;
        PendingUserYieldLedger pendingImpl = new PendingUserYieldLedger();
        bytes memory pendingCode = type(PendingUserYieldLedger).creationCode;
        function (uint256, FundingInput[] calldata, uint256) external returns (uint256, uint256, uint256) f = liability.recordFunding;
        ICuratorYieldLiabilityLedger(target).initialize(target, target, target, target);
        pending.checkpointMaturity(1);
    }
}
"""
    stage5_violations = collect_from_source(
        stage5_source,
        "contracts/Stage5Probe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    stage5_expected = {
        (5, "ICuratorYieldLiabilityLedger.recordFunding", "typed cast call"),
        (6, "ICuratorYieldLiabilityLedger.recordRecognitions", "typed variable call"),
        (7, "ICuratorYieldLiabilityLedger.recordCancellations", "ABI selector reference"),
        (8, "PendingUserYieldLedger.fundLot", "typed variable call"),
        (9, "PendingUserYieldLedger.consumePendingLot", "typed cast call"),
        (10, "PendingUserYieldLedger.claimMatured", "ABI selector reference"),
        (11, "CuratorYieldLiabilityLedger mutation surface", "production construction"),
        (12, "CuratorYieldLiabilityLedger mutation surface", "production creation-code reference"),
        (13, "PendingUserYieldLedger mutation surface", "production construction"),
        (14, "PendingUserYieldLedger mutation surface", "production creation-code reference"),
        (15, "ICuratorYieldLiabilityLedger.recordFunding", "typed function reference"),
        (16, "ICuratorYieldLiabilityLedger.initialize", "typed cast call"),
        (17, "PendingUserYieldLedger.checkpointMaturity", "typed variable call"),
    }
    stage5_actual = {(v.line, v.surface, v.shape) for v in stage5_violations}
    if stage5_actual != stage5_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (Stage-5 typed forms)")
        print(f"  expected: {sorted(stage5_expected)}")
        print(f"  actual:   {sorted(stage5_actual)}")
        return False

    stage5_alias_source = """\
import {ICuratorYieldLiabilityLedger as IL, CuratorYieldLiabilityLedger as CL} from "./Liability.sol";
import {PendingUserYieldLedger as PY} from "./Pending.sol";
import * as Carry from "./Carry.sol";
contract Stage5AliasProbe {
    IL internal liability;
    PY internal pending;
    function run(address target) external {
        IL(target).recordFunding(1, funding, 1);
        bytes4 a = IL.recordRecognitions.selector;
        CL liabilityImpl = new CL();
        bytes memory liabilityCode = type(Carry.CuratorYieldLiabilityLedger).creationCode;
        pending.consumePendingLot(1, 1, bytes32(0));
        bytes memory b = abi.encodeCall(PY.claimMatured, (target, 1));
        Carry.PendingUserYieldLedger pendingImpl = new Carry.PendingUserYieldLedger();
    }
}
"""
    stage5_alias_violations = collect_from_source(
        stage5_alias_source,
        "contracts/Stage5AliasProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    stage5_alias_expected = {
        (8, "ICuratorYieldLiabilityLedger.recordFunding", "typed cast call"),
        (9, "ICuratorYieldLiabilityLedger.recordRecognitions", "ABI selector reference"),
        (10, "CuratorYieldLiabilityLedger mutation surface", "production construction"),
        (11, "CuratorYieldLiabilityLedger mutation surface", "production creation-code reference"),
        (12, "PendingUserYieldLedger.consumePendingLot", "typed variable call"),
        (13, "PendingUserYieldLedger.claimMatured", "ABI selector reference"),
        (14, "PendingUserYieldLedger mutation surface", "production construction"),
    }
    stage5_alias_actual = {(v.line, v.surface, v.shape) for v in stage5_alias_violations}
    if stage5_alias_actual != stage5_alias_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (Stage-5 alias/namespace forms)")
        print(f"  expected: {sorted(stage5_alias_expected)}")
        print(f"  actual:   {sorted(stage5_alias_actual)}")
        return False

    stage5_low_level_source = """\
contract Stage5LowLevelProbe {
    function run(address target) external {
        bytes4 c = bytes4(keccak256("fundLot(bytes32,uint256,uint64,uint64)"));
        bytes memory ignoredC = abi.encodeWithSignature("fundLot(uint256)", 1);
        Unrelated(target).fundLot(1);
    }
}
"""
    stage5_low_level_violations = collect_from_source(
        stage5_low_level_source,
        "contracts/Stage5LowLevelProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    stage5_low_level_expected = {
        (3, "PendingUserYieldLedger.fundLot", "keccak signature literal"),
    }
    stage5_low_level_actual = {
        (v.line, v.surface, v.shape) for v in stage5_low_level_violations
    }
    if stage5_low_level_actual != stage5_low_level_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (Stage-5 low-level forms)")
        print(f"  expected: {sorted(stage5_low_level_expected)}")
        print(f"  actual:   {sorted(stage5_low_level_actual)}")
        return False

    indirection_source = """\
interface LocalLiabilityExact {
    struct FundingInput { bytes32 sourceKey; uint256 actualDebitNative; }
    function recordFunding(uint256, FundingInput[] calldata, uint256) external returns (uint256, uint256, uint256);
    function recordRecognitions(uint256) external;
}
interface LocalLiabilityWrong {
    function recordFunding(uint256) external;
}
contract LiabilityIndirectionProbe {
    mapping(address => ICuratorYieldLiabilityLedger) internal liabilities;
    function liabilityFor(address key) internal view returns (ICuratorYieldLiabilityLedger) {
        return liabilities[key];
    }
    function run(address key, ICuratorYieldLiabilityLedger.FundingInput[] calldata funding,
        ICuratorYieldLiabilityLedger.RecognitionInput[] calldata recognitions,
        LocalLiabilityExact localLedger, LocalLiabilityExact.FundingInput[] calldata localFunding,
        LocalLiabilityWrong wrongLedger) external {
        liabilities[key].recordFunding(1, funding, 1);
        liabilityFor(key).recordRecognitions(1, recognitions, 1);
        localLedger.recordFunding(1, localFunding, 1);
        localLedger.recordRecognitions(1);
        wrongLedger.recordFunding(1);
    }
}
"""
    indirection_violations = collect_from_source(
        indirection_source,
        "contracts/LiabilityIndirectionProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    indirection_expected = {
        (18, "ICuratorYieldLiabilityLedger.recordFunding", "typed mapping call"),
        (19, "ICuratorYieldLiabilityLedger.recordRecognitions", "typed return call"),
        (20, "ICuratorYieldLiabilityLedger.recordFunding", "typed variable call"),
    }
    indirection_actual = {
        (v.line, v.surface, v.shape) for v in indirection_violations
    }
    if indirection_actual != indirection_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (typed indirection forms)")
        print(f"  expected: {sorted(indirection_expected)}")
        print(f"  actual:   {sorted(indirection_actual)}")
        return False

    allocation_source = """\
interface LocalAllocationExact {
    function materializeUser(address, uint256) external returns (uint256, uint256);
    function recordFunding(uint256) external;
}
interface LocalAllocationWrong {
    function recordLiability(bytes32) external;
}
contract AllocationProbe {
    mapping(address => ILenderYieldAllocationLedger) internal allocations;
    ILenderYieldAllocationLedger internal allocation;
    function allocationFor(address key) internal view returns (ILenderYieldAllocationLedger) {
        return allocations[key];
    }
    function run(address target, address key, LocalAllocationExact localLedger,
        LocalAllocationWrong wrongLedger) external {
        ILenderYieldAllocationLedger(target).initialize(target, target);
        allocation.recordLiability(bytes32(uint256(1)), bytes32(uint256(2)), 1, 2, 3);
        bytes memory payload = abi.encodeCall(
            ILenderYieldAllocationLedger.recordFunding, (1, bytes32(uint256(3)), bytes32(uint256(4)), 5)
        );
        allocations[key].recordFunding(1, bytes32(uint256(3)), bytes32(uint256(4)), 5);
        allocationFor(key).materializeUser(target, 1);
        localLedger.materializeUser(target, 1);
        localLedger.recordFunding(1);
        wrongLedger.recordLiability(bytes32(uint256(1)));
        LenderYieldAllocationLedger deployed = new LenderYieldAllocationLedger();
        bytes memory code = type(LenderYieldAllocationLedger).creationCode;
    }
}
"""
    allocation_violations = collect_from_source(
        allocation_source,
        "contracts/AllocationProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    allocation_expected = {
        (16, "ILenderYieldAllocationLedger.initialize", "typed cast call"),
        (17, "ILenderYieldAllocationLedger.recordLiability", "typed variable call"),
        (19, "ILenderYieldAllocationLedger.recordFunding", "ABI selector reference"),
        (21, "ILenderYieldAllocationLedger.recordFunding", "typed mapping call"),
        (22, "ILenderYieldAllocationLedger.materializeUser", "typed return call"),
        (23, "ILenderYieldAllocationLedger.materializeUser", "typed variable call"),
        (26, "LenderYieldAllocationLedger mutation surface", "production construction"),
        (27, "LenderYieldAllocationLedger mutation surface", "production creation-code reference"),
    }
    allocation_actual = {
        (v.line, v.surface, v.shape) for v in allocation_violations
    }
    if allocation_actual != allocation_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (lender allocation forms)")
        print(f"  expected: {sorted(allocation_expected)}")
        print(f"  actual:   {sorted(allocation_actual)}")
        return False

    direct_family_source = """\
import {DirectVenueFamilyFactory as DF, DirectVenueFamilyBinding as DB} from "./DirectFamily.sol";
interface LocalFactoryExact {
    function createBinding(address, address, address, address) external returns (address);
}
interface LocalFactoryWrong {
    function createBinding(address) external returns (address);
}
contract DirectFamilyProbe {
    mapping(address => DF) internal factories;
    DF internal factory;
    function factoryFor(address key) internal view returns (DF) { return factories[key]; }
    function run(address target, address key, LocalFactoryExact localFactory,
        LocalFactoryWrong wrongFactory) external {
        DF(target).createBinding(target, target, address(0), address(0));
        factory.createBinding(target, target, address(0), address(0));
        bytes memory payload = abi.encodeCall(DF.createBinding, (target, target, address(0), address(0)));
        factories[key].createBinding(target, target, address(0), address(0));
        factoryFor(key).createBinding(target, target, address(0), address(0));
        localFactory.createBinding(target, target, address(0), address(0));
        function (address, address, address, address) external returns (address) f = factory.createBinding;
        bytes memory raw = abi.encodeWithSignature("createBinding(address,address,address,address)");
        bytes4 computed = bytes4(keccak256("createBinding(address,address,address,address)"));
        wrongFactory.createBinding(target);
        factory.predictBinding(target, target, address(0), address(0));
        bytes4 viewSelector = DF.predictBinding.selector;
        factory.configurationHash(target, target, address(0), address(0));
        factory.isFactoryBinding(target);
        bytes4 recognitionSelector = DF.isFactoryBinding.selector;
        bytes memory wrongRaw = abi.encodeWithSignature("createBinding(address)", target);
        DF deployedFactory = new DF(bytes32(uint256(1)), 1, 1, bytes32(uint256(2)));
        bytes memory factoryCode = type(DF).creationCode;
        DB deployedBinding = new DB();
        bytes memory bindingCode = type(DB).creationCode;
    }
}
"""
    direct_family_violations = collect_from_source(
        direct_family_source,
        "contracts/DirectFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    direct_family_expected = {
        (14, "DirectVenueFamilyFactory.createBinding", "typed cast call"),
        (15, "DirectVenueFamilyFactory.createBinding", "typed variable call"),
        (16, "DirectVenueFamilyFactory.createBinding", "ABI selector reference"),
        (17, "DirectVenueFamilyFactory.createBinding", "typed mapping call"),
        (18, "DirectVenueFamilyFactory.createBinding", "typed return call"),
        (19, "DirectVenueFamilyFactory.createBinding", "typed variable call"),
        (20, "DirectVenueFamilyFactory.createBinding", "typed function reference"),
        (21, "DirectVenueFamilyFactory.createBinding", "ABI signature literal"),
        (22, "DirectVenueFamilyFactory.createBinding", "keccak signature literal"),
        (30, "DirectVenueFamilyFactory construction surface", "production construction"),
        (31, "DirectVenueFamilyFactory construction surface", "production creation-code reference"),
        (32, "DirectVenueFamilyBinding construction surface", "production construction"),
        (33, "DirectVenueFamilyBinding construction surface", "production creation-code reference"),
    }
    direct_family_actual = {
        (v.line, v.surface, v.shape) for v in direct_family_violations
    }
    if direct_family_actual != direct_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (direct-family forms)")
        print(f"  expected: {sorted(direct_family_expected)}")
        print(f"  actual:   {sorted(direct_family_actual)}")
        return False

    synchronous_family_source = """\
import {SynchronousTerminal4626Factory as SF} from "./SynchronousFactory.sol";
import {SynchronousTerminal4626 as ST} from "./SynchronousTerminal.sol";
interface LocalSynchronousFactoryExact {
    function createTerminal(address, address) external returns (address);
}
interface LocalSynchronousFactoryWrong {
    function createTerminal(address) external returns (address);
}
contract SynchronousFamilyProbe {
    mapping(address => SF) internal factories;
    SF internal factory;
    function factoryFor(address key) internal view returns (SF) { return factories[key]; }
    function run(address target, address key, LocalSynchronousFactoryExact localFactory,
        LocalSynchronousFactoryWrong wrongFactory) external {
        SF(target).createTerminal(target, target);
        factory.createTerminal(target, target);
        bytes memory payload = abi.encodeCall(SF.createTerminal, (target, target));
        factories[key].createTerminal(target, target);
        factoryFor(key).createTerminal(target, target);
        localFactory.createTerminal(target, target);
        function (address, address) external returns (address) f = factory.createTerminal;
        bytes4 selector = SF.createTerminal.selector;
        bytes memory raw = abi.encodeWithSignature("createTerminal(address,address)", target, target);
        bytes4 computed = bytes4(keccak256("createTerminal(address,address)"));
        wrongFactory.createTerminal(target);
        factory.predictTerminal(target, target);
        bytes4 viewSelector = SF.predictTerminal.selector;
        factory.configurationHash(target, target);
        factory.terminalFor(bytes32(0));
        factory.isFactoryTerminal(target);
        factory.allTerminalsLength();
        bytes memory wrongRaw = abi.encodeWithSignature("createTerminal(address)", target);
        SF deployedFactory = new SF(bytes32(uint256(1)), 1);
        bytes memory factoryCode = type(SF).creationCode;
        ST deployedTerminal = new ST(bytes32(uint256(1)), 1, target, target, 1, bytes32(uint256(2)));
        bytes memory terminalCode = type(ST).creationCode;
    }
}
"""
    synchronous_family_violations = collect_from_source(
        synchronous_family_source,
        "contracts/SynchronousFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    synchronous_family_expected = {
        (15, "SynchronousTerminal4626Factory.createTerminal", "typed cast call"),
        (16, "SynchronousTerminal4626Factory.createTerminal", "typed variable call"),
        (17, "SynchronousTerminal4626Factory.createTerminal", "ABI selector reference"),
        (18, "SynchronousTerminal4626Factory.createTerminal", "typed mapping call"),
        (19, "SynchronousTerminal4626Factory.createTerminal", "typed return call"),
        (20, "SynchronousTerminal4626Factory.createTerminal", "typed variable call"),
        (21, "SynchronousTerminal4626Factory.createTerminal", "typed function reference"),
        (22, "SynchronousTerminal4626Factory.createTerminal", "ABI selector reference"),
        (23, "SynchronousTerminal4626Factory.createTerminal", "ABI signature literal"),
        (24, "SynchronousTerminal4626Factory.createTerminal", "keccak signature literal"),
        (33, "SynchronousTerminal4626Factory construction surface", "production construction"),
        (34, "SynchronousTerminal4626Factory construction surface", "production creation-code reference"),
        (35, "SynchronousTerminal4626 construction surface", "production construction"),
        (36, "SynchronousTerminal4626 construction surface", "production creation-code reference"),
    }
    synchronous_family_actual = {
        (v.line, v.surface, v.shape) for v in synchronous_family_violations
    }
    if synchronous_family_actual != synchronous_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (synchronous-family forms)")
        print(f"  expected: {sorted(synchronous_family_expected)}")
        print(f"  actual:   {sorted(synchronous_family_actual)}")
        return False

    scheduled_family_source = """\
import {ScheduledOneShot4626Factory as SF} from "./ScheduledFactory.sol";
import {ScheduledOneShot4626 as ST} from "./ScheduledTerminal.sol";
import {IScheduledOneShot4626 as SI} from "./ScheduledInterface.sol";
interface LocalScheduledFactoryExact { function createTerminal(address, address, address) external returns (address); }
interface LocalScheduledFactoryWrong { function createTerminal(address) external returns (address); }
interface LocalScheduledTerminalExact { function requestExit(uint256, uint256) external returns (uint256, bytes32); function finalizeExit() external returns (uint256, uint256); }
interface LocalScheduledTerminalWrong { function requestExit(uint256) external returns (uint256); function finalizeExit(uint256) external returns (uint256); }
contract ScheduledFamilyProbe {
    mapping(address => SF) internal factories;
    mapping(address => SI) internal terminals;
    SF internal factory;
    SI internal terminal;
    function factoryFor(address key) internal view returns (SF) { return factories[key]; }
    function terminalFor(address key) internal view returns (SI) { return terminals[key]; }
    function run(address target, address key, LocalScheduledFactoryExact localFactory, LocalScheduledFactoryWrong wrongFactory, LocalScheduledTerminalExact localTerminal, LocalScheduledTerminalWrong wrongTerminal) external {
        SF(target).createTerminal(target, target, target);
        factory.createTerminal(target, target, target);
        bytes memory factoryPayload = abi.encodeCall(SF.createTerminal, (target, target, target));
        factories[key].createTerminal(target, target, target);
        factoryFor(key).createTerminal(target, target, target);
        localFactory.createTerminal(target, target, target);
        function (address, address, address) external returns (address) factoryFn = factory.createTerminal;
        bytes4 factorySelector = SF.createTerminal.selector;
        bytes memory factoryRaw = abi.encodeWithSignature("createTerminal(address,address,address)", target, target, target);
        bytes4 factoryComputed = bytes4(keccak256("createTerminal(address,address,address)"));
        wrongFactory.createTerminal(target);
        terminal.requestExit(1, 1);
        SI(target).finalizeExit();
        bytes memory requestPayload = abi.encodeCall(SI.requestExit, (1, 1));
        bytes memory finalizePayload = abi.encodeCall(SI.finalizeExit, ());
        terminals[key].requestExit(1, 1);
        terminalFor(key).finalizeExit();
        localTerminal.requestExit(1, 1);
        localTerminal.finalizeExit();
        function (uint256, uint256) external returns (uint256, bytes32) requestFn = terminal.requestExit;
        function () external returns (uint256, uint256) finalizeFn = terminal.finalizeExit;
        bytes4 requestSelector = SI.requestExit.selector;
        bytes4 finalizeSelector = SI.finalizeExit.selector;
        bytes memory requestRaw = abi.encodeWithSignature("requestExit(uint256,uint256)", 1, 1);
        bytes memory finalizeRaw = abi.encodeWithSignature("finalizeExit()");
        bytes4 requestComputed = bytes4(keccak256("requestExit(uint256,uint256)"));
        bytes4 finalizeComputed = bytes4(keccak256("finalizeExit()"));
        wrongTerminal.requestExit(1);
        wrongTerminal.finalizeExit(1);
        factory.predictTerminal(target, target, target);
        terminal.totalAssets();
        bytes memory wrongFactoryRaw = abi.encodeWithSignature("createTerminal(address)", target);
        bytes memory wrongRequestRaw = abi.encodeWithSignature("requestExit(uint256)", 1);
        bytes memory wrongFinalizeRaw = abi.encodeWithSignature("finalizeExit(uint256)", 1);
        SF deployedFactory = new SF(bytes32(uint256(1)), 1);
        bytes memory factoryCode = type(SF).creationCode;
        ST deployedTerminal = new ST(bytes32(uint256(1)), 1, target, target, target, 3, bytes32(uint256(2)));
        bytes memory terminalCode = type(ST).creationCode;
    }
}
"""
    scheduled_family_violations = collect_from_source(
        scheduled_family_source,
        "contracts/ScheduledFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    scheduled_family_expected = {
        (16, "ScheduledOneShot4626Factory.createTerminal", "typed cast call"),
        (17, "ScheduledOneShot4626Factory.createTerminal", "typed variable call"),
        (18, "ScheduledOneShot4626Factory.createTerminal", "ABI selector reference"),
        (19, "ScheduledOneShot4626Factory.createTerminal", "typed mapping call"),
        (20, "ScheduledOneShot4626Factory.createTerminal", "typed return call"),
        (21, "ScheduledOneShot4626Factory.createTerminal", "typed variable call"),
        (22, "ScheduledOneShot4626Factory.createTerminal", "typed function reference"),
        (23, "ScheduledOneShot4626Factory.createTerminal", "ABI selector reference"),
        (24, "ScheduledOneShot4626Factory.createTerminal", "ABI signature literal"),
        (25, "ScheduledOneShot4626Factory.createTerminal", "keccak signature literal"),
        (27, "IScheduledOneShot4626.requestExit", "typed variable call"),
        (28, "IScheduledOneShot4626.finalizeExit", "typed cast call"),
        (29, "IScheduledOneShot4626.requestExit", "ABI selector reference"),
        (30, "IScheduledOneShot4626.finalizeExit", "ABI selector reference"),
        (31, "IScheduledOneShot4626.requestExit", "typed mapping call"),
        (32, "IScheduledOneShot4626.finalizeExit", "typed return call"),
        (33, "IScheduledOneShot4626.requestExit", "typed variable call"),
        (34, "IScheduledOneShot4626.finalizeExit", "typed variable call"),
        (35, "IScheduledOneShot4626.requestExit", "typed function reference"),
        (36, "IScheduledOneShot4626.finalizeExit", "typed function reference"),
        (37, "IScheduledOneShot4626.requestExit", "ABI selector reference"),
        (38, "IScheduledOneShot4626.finalizeExit", "ABI selector reference"),
        (39, "IScheduledOneShot4626.requestExit", "ABI signature literal"),
        (40, "IScheduledOneShot4626.finalizeExit", "ABI signature literal"),
        (41, "IScheduledOneShot4626.requestExit", "keccak signature literal"),
        (42, "IScheduledOneShot4626.finalizeExit", "keccak signature literal"),
        (50, "ScheduledOneShot4626Factory construction surface", "production construction"),
        (51, "ScheduledOneShot4626Factory construction surface", "production creation-code reference"),
        (52, "ScheduledOneShot4626 construction surface", "production construction"),
        (53, "ScheduledOneShot4626 construction surface", "production creation-code reference"),
    }
    scheduled_family_actual = {
        (v.line, v.surface, v.shape) for v in scheduled_family_violations
    }
    if scheduled_family_actual != scheduled_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (scheduled-one-shot forms)")
        print(f"  expected: {sorted(scheduled_family_expected)}")
        print(f"  actual:   {sorted(scheduled_family_actual)}")
        return False

    streaming_family_source = """\
import {StreamingClaim4626Factory as SF} from "./StreamingFactory.sol";
import {StreamingClaim4626 as ST} from "./StreamingTerminal.sol";
import {IStreamingClaim4626 as SI} from "./StreamingInterface.sol";
interface LocalStreamingFactoryExact { function createTerminal(address, address, address) external returns (address); }
interface LocalStreamingFactoryWrong { function createTerminal(address) external returns (address); }
interface LocalStreamingTerminalExact { function requestExit(uint256, uint256) external returns (uint256, bytes32, uint256); function progressExit() external returns (uint256, uint256, uint256, bool); }
interface LocalStreamingTerminalWrong { function requestExit(uint256) external returns (uint256); function progressExit(uint256) external returns (uint256); }
contract StreamingFamilyProbe {
    mapping(address => SF) internal factories;
    mapping(address => SI) internal terminals;
    SF internal factory;
    SI internal terminal;
    function factoryFor(address key) internal view returns (SF) { return factories[key]; }
    function terminalFor(address key) internal view returns (SI) { return terminals[key]; }
    function run(address target, address key, LocalStreamingFactoryExact localFactory, LocalStreamingFactoryWrong wrongFactory, LocalStreamingTerminalExact localTerminal, LocalStreamingTerminalWrong wrongTerminal) external {
        SF(target).createTerminal(target, target, target);
        factory.createTerminal(target, target, target);
        bytes memory factoryPayload = abi.encodeCall(SF.createTerminal, (target, target, target));
        factories[key].createTerminal(target, target, target);
        factoryFor(key).createTerminal(target, target, target);
        localFactory.createTerminal(target, target, target);
        function (address, address, address) external returns (address) factoryFn = factory.createTerminal;
        bytes4 factorySelector = SF.createTerminal.selector;
        bytes memory factoryRaw = abi.encodeWithSignature("createTerminal(address,address,address)", target, target, target);
        bytes4 factoryComputed = bytes4(keccak256("createTerminal(address,address,address)"));
        wrongFactory.createTerminal(target);
        terminal.requestExit(1, 1);
        SI(target).progressExit();
        bytes memory requestPayload = abi.encodeCall(SI.requestExit, (1, 1));
        bytes memory progressPayload = abi.encodeCall(SI.progressExit, ());
        terminals[key].requestExit(1, 1);
        terminalFor(key).progressExit();
        localTerminal.requestExit(1, 1);
        localTerminal.progressExit();
        function (uint256, uint256) external returns (uint256, bytes32, uint256) requestFn = terminal.requestExit;
        function () external returns (uint256, uint256, uint256, bool) progressFn = terminal.progressExit;
        bytes4 requestSelector = SI.requestExit.selector;
        bytes4 progressSelector = SI.progressExit.selector;
        bytes memory requestRaw = abi.encodeWithSignature("requestExit(uint256,uint256)", 1, 1);
        bytes memory progressRaw = abi.encodeWithSignature("progressExit()");
        bytes4 requestComputed = bytes4(keccak256("requestExit(uint256,uint256)"));
        bytes4 progressComputed = bytes4(keccak256("progressExit()"));
        wrongTerminal.requestExit(1);
        wrongTerminal.progressExit(1);
        factory.predictTerminal(target, target, target);
        terminal.totalAssets();
        bytes memory wrongFactoryRaw = abi.encodeWithSignature("createTerminal(address)", target);
        bytes memory wrongRequestRaw = abi.encodeWithSignature("requestExit(uint256)", 1);
        bytes memory wrongProgressRaw = abi.encodeWithSignature("progressExit(uint256)", 1);
        SF deployedFactory = new SF(bytes32(uint256(1)), 1);
        bytes memory factoryCode = type(SF).creationCode;
        ST deployedTerminal = new ST(bytes32(uint256(1)), 1, target, target, target, 1, bytes32(uint256(2)));
        bytes memory terminalCode = type(ST).creationCode;
    }
}
"""
    streaming_family_violations = collect_from_source(
        streaming_family_source,
        "contracts/StreamingFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    # Several families intentionally share createTerminal(address,address,address)
    # and requestExit(uint256,uint256). Untyped raw signatures and locally
    # duplicated interfaces therefore carry the earlier scheduled-family label,
    # while imported/aliased canonical family types remain family-specific.
    # Either label is a hard dormant-boundary failure.
    streaming_family_expected = {
        (16, "StreamingClaim4626Factory.createTerminal", "typed cast call"),
        (17, "StreamingClaim4626Factory.createTerminal", "typed variable call"),
        (18, "StreamingClaim4626Factory.createTerminal", "ABI selector reference"),
        (19, "StreamingClaim4626Factory.createTerminal", "typed mapping call"),
        (20, "StreamingClaim4626Factory.createTerminal", "typed return call"),
        (21, "ScheduledOneShot4626Factory.createTerminal", "typed variable call"),
        (22, "StreamingClaim4626Factory.createTerminal", "typed function reference"),
        (23, "StreamingClaim4626Factory.createTerminal", "ABI selector reference"),
        (24, "ScheduledOneShot4626Factory.createTerminal", "ABI signature literal"),
        (25, "ScheduledOneShot4626Factory.createTerminal", "keccak signature literal"),
        (27, "IStreamingClaim4626.requestExit", "typed variable call"),
        (28, "IStreamingClaim4626.progressExit", "typed cast call"),
        (29, "IStreamingClaim4626.requestExit", "ABI selector reference"),
        (30, "IStreamingClaim4626.progressExit", "ABI selector reference"),
        (31, "IStreamingClaim4626.requestExit", "typed mapping call"),
        (32, "IStreamingClaim4626.progressExit", "typed return call"),
        (33, "IScheduledOneShot4626.requestExit", "typed variable call"),
        (34, "IStreamingClaim4626.progressExit", "typed variable call"),
        (35, "IStreamingClaim4626.requestExit", "typed function reference"),
        (36, "IStreamingClaim4626.progressExit", "typed function reference"),
        (37, "IStreamingClaim4626.requestExit", "ABI selector reference"),
        (38, "IStreamingClaim4626.progressExit", "ABI selector reference"),
        (39, "IScheduledOneShot4626.requestExit", "ABI signature literal"),
        (40, "IStreamingClaim4626.progressExit", "ABI signature literal"),
        (41, "IScheduledOneShot4626.requestExit", "keccak signature literal"),
        (42, "IStreamingClaim4626.progressExit", "keccak signature literal"),
        (50, "StreamingClaim4626Factory construction surface", "production construction"),
        (51, "StreamingClaim4626Factory construction surface", "production creation-code reference"),
        (52, "StreamingClaim4626 construction surface", "production construction"),
        (53, "StreamingClaim4626 construction surface", "production creation-code reference"),
    }
    streaming_family_actual = {
        (v.line, v.surface, v.shape) for v in streaming_family_violations
    }
    if streaming_family_actual != streaming_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (streaming-claim forms)")
        print(f"  expected: {sorted(streaming_family_expected)}")
        print(f"  actual:   {sorted(streaming_family_actual)}")
        return False

    auction_family_source = """\
import {AuctionStreaming4626Factory as AF} from "./AuctionFactory.sol";
import {AuctionStreaming4626 as AT} from "./AuctionTerminal.sol";
import {IAuctionStreaming4626 as AI} from "./AuctionInterface.sol";
contract AuctionFamilyProbe {
    AF internal factory;
    AI internal terminal;
    function run(address target) external {
        AF(target).createTerminal(target, target, target);
        factory.createTerminal(target, target, target);
        bytes memory factoryPayload = abi.encodeCall(AF.createTerminal, (target, target, target));
        terminal.startExit(1, 1);
        AI(target).checkpointExit();
        terminal.rekickExit();
        bytes memory startPayload = abi.encodeCall(AI.startExit, (1, 1));
        bytes4 checkpointSelector = AI.checkpointExit.selector;
        bytes memory rekickRaw = abi.encodeWithSignature("rekickExit()");
        bytes4 startComputed = bytes4(keccak256("startExit(uint256,uint256)"));
        AF deployedFactory = new AF(bytes32(uint256(1)), 1, target, target);
        bytes memory factoryCode = type(AF).creationCode;
        AT deployedTerminal = new AT(bytes32(uint256(1)), 1, target, target, target, 1, bytes32(uint256(2)));
        bytes memory terminalCode = type(AT).creationCode;
    }
}
"""
    auction_family_violations = collect_from_source(
        auction_family_source,
        "contracts/AuctionFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    auction_family_expected = {
        (8, "AuctionStreaming4626Factory.createTerminal", "typed cast call"),
        (9, "AuctionStreaming4626Factory.createTerminal", "typed variable call"),
        (10, "AuctionStreaming4626Factory.createTerminal", "ABI selector reference"),
        (11, "IAuctionStreaming4626.startExit", "typed variable call"),
        (12, "IAuctionStreaming4626.checkpointExit", "typed cast call"),
        (13, "IAuctionStreaming4626.rekickExit", "typed variable call"),
        (14, "IAuctionStreaming4626.startExit", "ABI selector reference"),
        (15, "IAuctionStreaming4626.checkpointExit", "ABI selector reference"),
        (16, "IAuctionStreaming4626.rekickExit", "ABI signature literal"),
        (17, "IAuctionStreaming4626.startExit", "keccak signature literal"),
        (18, "AuctionStreaming4626Factory construction surface", "production construction"),
        (19, "AuctionStreaming4626Factory construction surface", "production creation-code reference"),
        (20, "AuctionStreaming4626 construction surface", "production construction"),
        (21, "AuctionStreaming4626 construction surface", "production creation-code reference"),
    }
    auction_family_actual = {
        (v.line, v.surface, v.shape) for v in auction_family_violations
    }
    if auction_family_actual != auction_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (auction-streaming forms)")
        print(f"  expected: {sorted(auction_family_expected)}")
        print(f"  actual:   {sorted(auction_family_actual)}")
        return False

    intermediate_family_source = """\
import {IntermediateSettlement4626Factory as IF} from "./IntermediateFactory.sol";
import {IntermediateSettlement4626 as IT} from "./IntermediateTerminal.sol";
import {IIntermediateSettlement4626 as II} from "./IntermediateInterface.sol";
contract IntermediateFamilyProbe {
    IF internal factory;
    II internal terminal;
    function run(address target) external {
        IF(target).createTerminal(target, target, target, target, target);
        factory.createTerminal(target, target, target, target, target);
        bytes memory factoryPayload = abi.encodeCall(IF.createTerminal, (target, target, target, target, target));
        terminal.requestExit(1, 1);
        II(target).claimIntermediate();
        terminal.convertIntermediate(1);
        bytes memory requestPayload = abi.encodeCall(II.requestExit, (1, 1));
        bytes4 claimSelector = II.claimIntermediate.selector;
        bytes memory convertRaw = abi.encodeWithSignature("convertIntermediate(uint256)", 1);
        bytes4 requestComputed = bytes4(keccak256("requestExit(uint256,uint256)"));
        IF deployedFactory = new IF(bytes32(uint256(1)), 1, target, target);
        bytes memory factoryCode = type(IF).creationCode;
        IT deployedTerminal = new IT(bytes32(uint256(1)), 1, target, target, target, target, target, 1, bytes32(uint256(2)));
        bytes memory terminalCode = type(IT).creationCode;
    }
}
"""
    intermediate_family_violations = collect_from_source(
        intermediate_family_source,
        "contracts/IntermediateFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    intermediate_family_expected = {
        (8, "IntermediateSettlement4626Factory.createTerminal", "typed cast call"),
        (9, "IntermediateSettlement4626Factory.createTerminal", "typed variable call"),
        (10, "IntermediateSettlement4626Factory.createTerminal", "ABI selector reference"),
        (11, "IIntermediateSettlement4626.requestExit", "typed variable call"),
        (12, "IIntermediateSettlement4626.claimIntermediate", "typed cast call"),
        (13, "IIntermediateSettlement4626.convertIntermediate", "typed variable call"),
        (14, "IIntermediateSettlement4626.requestExit", "ABI selector reference"),
        (15, "IIntermediateSettlement4626.claimIntermediate", "ABI selector reference"),
        (16, "IIntermediateSettlement4626.convertIntermediate", "ABI signature literal"),
        (17, "IScheduledOneShot4626.requestExit", "keccak signature literal"),
        (18, "IntermediateSettlement4626Factory construction surface", "production construction"),
        (19, "IntermediateSettlement4626Factory construction surface", "production creation-code reference"),
        (20, "IntermediateSettlement4626 construction surface", "production construction"),
        (21, "IntermediateSettlement4626 construction surface", "production creation-code reference"),
    }
    intermediate_family_actual = {
        (v.line, v.surface, v.shape) for v in intermediate_family_violations
    }
    if intermediate_family_actual != intermediate_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (intermediate-settlement forms)")
        print(f"  expected: {sorted(intermediate_family_expected)}")
        print(f"  actual:   {sorted(intermediate_family_actual)}")
        return False

    cancellable_family_source = """\
import {CancellableStreaming4626Factory as CF} from "./CancellableFactory.sol";
import {CancellableStreaming4626 as CT} from "./CancellableTerminal.sol";
import {ICancellableStreaming4626 as CI} from "./CancellableInterface.sol";
contract CancellableFamilyProbe {
    CF internal factory;
    CI internal terminal;
    function run(address target) external {
        CF(target).createTerminal(target, target, target);
        factory.createTerminal(target, target, target);
        bytes memory factoryPayload = abi.encodeCall(CF.createTerminal, (target, target, target));
        terminal.requestExit(1, 1);
        CI(target).progressExit();
        terminal.cancelExit();
        bytes memory requestPayload = abi.encodeCall(CI.requestExit, (1, 1));
        bytes4 progressSelector = CI.progressExit.selector;
        bytes memory cancelRaw = abi.encodeWithSignature("cancelExit()");
        bytes4 requestComputed = bytes4(keccak256("requestExit(uint256,uint256)"));
        CF deployedFactory = new CF(bytes32(uint256(1)), 1, target, target);
        bytes memory factoryCode = type(CF).creationCode;
        CT deployedTerminal = new CT(bytes32(uint256(1)), 1, target, target, target, 1, bytes32(uint256(2)));
        bytes memory terminalCode = type(CT).creationCode;
    }
}
"""
    cancellable_family_violations = collect_from_source(
        cancellable_family_source,
        "contracts/CancellableFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    cancellable_family_expected = {
        (8, "CancellableStreaming4626Factory.createTerminal", "typed cast call"),
        (9, "CancellableStreaming4626Factory.createTerminal", "typed variable call"),
        (10, "CancellableStreaming4626Factory.createTerminal", "ABI selector reference"),
        (11, "ICancellableStreaming4626.requestExit", "typed variable call"),
        (12, "ICancellableStreaming4626.progressExit", "typed cast call"),
        (13, "ICancellableStreaming4626.cancelExit", "typed variable call"),
        (14, "ICancellableStreaming4626.requestExit", "ABI selector reference"),
        (15, "ICancellableStreaming4626.progressExit", "ABI selector reference"),
        (16, "ICancellableStreaming4626.cancelExit", "ABI signature literal"),
        (17, "IScheduledOneShot4626.requestExit", "keccak signature literal"),
        (18, "CancellableStreaming4626Factory construction surface", "production construction"),
        (19, "CancellableStreaming4626Factory construction surface", "production creation-code reference"),
        (20, "CancellableStreaming4626 construction surface", "production construction"),
        (21, "CancellableStreaming4626 construction surface", "production creation-code reference"),
    }
    cancellable_family_actual = {
        (v.line, v.surface, v.shape) for v in cancellable_family_violations
    }
    if cancellable_family_actual != cancellable_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (cancellable-streaming forms)")
        print(f"  expected: {sorted(cancellable_family_expected)}")
        print(f"  actual:   {sorted(cancellable_family_actual)}")
        return False

    push_family_source = """\
import {PushStreaming4626Factory as PF} from "./PushFactory.sol";
import {PushStreaming4626 as PT} from "./PushTerminal.sol";
import {IPushStreaming4626 as PI} from "./PushInterface.sol";
contract PushFamilyProbe {
    PF internal factory;
    PI internal terminal;
    function run(address target) external {
        PF(target).createTerminal(target, target, target);
        factory.createTerminal(target, target, target);
        bytes memory factoryPayload = abi.encodeCall(PF.createTerminal, (target, target, target));
        terminal.requestExit(1, 1);
        PI(target).checkpointExit();
        bytes memory requestPayload = abi.encodeCall(PI.requestExit, (1, 1));
        bytes4 checkpointSelector = PI.checkpointExit.selector;
        bytes memory checkpointRaw = abi.encodeWithSignature("checkpointExit()");
        bytes4 requestComputed = bytes4(keccak256("requestExit(uint256,uint256)"));
        PF deployedFactory = new PF(bytes32(uint256(1)), 1, target, target);
        bytes memory factoryCode = type(PF).creationCode;
        PT deployedTerminal = new PT(bytes32(uint256(1)), 1, target, target, target, 1, bytes32(uint256(2)));
        bytes memory terminalCode = type(PT).creationCode;
    }
}
"""
    push_family_violations = collect_from_source(
        push_family_source,
        "contracts/PushFamilyProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    push_family_expected = {
        (8, "PushStreaming4626Factory.createTerminal", "typed cast call"),
        (9, "PushStreaming4626Factory.createTerminal", "typed variable call"),
        (10, "PushStreaming4626Factory.createTerminal", "ABI selector reference"),
        (11, "IPushStreaming4626.requestExit", "typed variable call"),
        (12, "IPushStreaming4626.checkpointExit", "typed cast call"),
        (13, "IPushStreaming4626.requestExit", "ABI selector reference"),
        (14, "IPushStreaming4626.checkpointExit", "ABI selector reference"),
        (15, "IPushStreaming4626.checkpointExit", "ABI signature literal"),
        (16, "IScheduledOneShot4626.requestExit", "keccak signature literal"),
        (17, "PushStreaming4626Factory construction surface", "production construction"),
        (18, "PushStreaming4626Factory construction surface", "production creation-code reference"),
        (19, "PushStreaming4626 construction surface", "production construction"),
        (20, "PushStreaming4626 construction surface", "production creation-code reference"),
    }
    push_family_actual = {(v.line, v.surface, v.shape) for v in push_family_violations}
    if push_family_actual != push_family_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (push-streaming forms)")
        print(f"  expected: {sorted(push_family_expected)}")
        print(f"  actual:   {sorted(push_family_actual)}")
        return False

    stage6_source = """\
import {IKeeperExecutionReserveLedger as IK, KeeperExecutionReserveLedger as KR} from "./Keeper.sol";
import {AsyncAdapterDescriptor as AD} from "./Descriptor.sol";
import * as Carry from "./Carry.sol";
contract Stage6Probe {
    IK internal reserve;
    string constant CONTRIBUTION = "recordContribution(bytes32,address,uint256,uint256)";
    function run(address target) external {
        IK(target).initialize(target, target);
        reserve.recordWithdrawal(bytes32(0), 1);
        bytes memory a = abi.encodeCall(IK.debitExecution, (bytes32(0), bytes32(0), 1));
        bytes memory b = abi.encodeWithSignature(CONTRIBUTION, bytes32(0), target, 1, 1);
        bytes4 c = bytes4(keccak256("debitExecution(bytes32,bytes32,uint256)"));
        KR reserveImpl = new KR();
        bytes memory reserveCode = type(Carry.KeeperExecutionReserveLedger).creationCode;
        AD descriptor = new AD(target, target, target, address(0), address(0), 1);
        bytes memory descriptorCode = type(Carry.AsyncAdapterDescriptor).creationCode;
        function (bytes32, bytes32, uint256) external returns (uint256) f = reserve.debitExecution;
    }
}
"""
    stage6_violations = collect_from_source(
        stage6_source,
        "contracts/Stage6Probe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    stage6_expected = {
        (8, "IKeeperExecutionReserveLedger.initialize", "typed cast call"),
        (9, "IKeeperExecutionReserveLedger.recordWithdrawal", "typed variable call"),
        (10, "IKeeperExecutionReserveLedger.debitExecution", "ABI selector reference"),
        (11, "IKeeperExecutionReserveLedger.recordContribution", "ABI signature constant"),
        (12, "IKeeperExecutionReserveLedger.debitExecution", "keccak signature literal"),
        (13, "KeeperExecutionReserveLedger mutation surface", "production construction"),
        (14, "KeeperExecutionReserveLedger mutation surface", "production creation-code reference"),
        (15, "AsyncAdapterDescriptor immutable binding surface", "production construction"),
        (16, "AsyncAdapterDescriptor immutable binding surface", "production creation-code reference"),
        (17, "IKeeperExecutionReserveLedger.debitExecution", "typed function reference"),
    }
    stage6_actual = {(v.line, v.surface, v.shape) for v in stage6_violations}
    if stage6_actual != stage6_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (Stage-6 keeper/descriptor forms)")
        print(f"  expected: {sorted(stage6_expected)}")
        print(f"  actual:   {sorted(stage6_actual)}")
        return False

    credit_source = """\
import {IPairedRevenueCreditLedger as CreditBase, PairedRevenueCreditLedger as CreditImpl} from "./Credit.sol";
import * as Carry from "./Carry.sol";
interface CreditAlias is CreditBase {}
interface CreditGrandchild is CreditAlias {}
contract CreditProbe {
    CreditGrandchild internal credit;
    string constant CONSUME = "consumeCredit(address,bytes32,bytes32,uint256)";
    function run(address target) external {
        IPairedRevenueCreditLedger(target).initialize(target);
        credit.recordCredit(target, bytes32(0), 1);
        bytes memory a = abi.encodeCall(Carry.IPairedRevenueCreditLedger.consumeCredit, (target, bytes32(0), bytes32(0), 1));
        bytes memory b = abi.encodeWithSignature(CONSUME, target, bytes32(0), bytes32(0), 1);
        bytes4 c = bytes4(keccak256("recordCredit(address,bytes32,uint256)"));
        CreditImpl implementation = new CreditImpl();
        bytes memory code = type(Carry.PairedRevenueCreditLedger).creationCode;
        function (address, bytes32, bytes32, uint256) external returns (bool) f = credit.consumeCredit;
    }
}
"""
    credit_violations = collect_from_source(
        credit_source,
        "contracts/CreditProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    credit_expected = {
        (9, "IPairedRevenueCreditLedger.initialize", "typed cast call"),
        (10, "IPairedRevenueCreditLedger.recordCredit", "member call"),
        (10, "IPairedRevenueCreditLedger.recordCredit", "typed variable call"),
        (11, "IPairedRevenueCreditLedger.consumeCredit", "ABI selector reference"),
        (11, "IPairedRevenueCreditLedger.consumeCredit", "function reference"),
        (12, "IPairedRevenueCreditLedger.consumeCredit", "ABI signature constant"),
        (13, "IPairedRevenueCreditLedger.recordCredit", "keccak signature literal"),
        (14, "PairedRevenueCreditLedger mutation surface", "production construction"),
        (15, "PairedRevenueCreditLedger mutation surface", "production creation-code reference"),
        (16, "IPairedRevenueCreditLedger.consumeCredit", "typed function reference"),
        (16, "IPairedRevenueCreditLedger.consumeCredit", "function reference"),
    }
    credit_actual = {(v.line, v.surface, v.shape) for v in credit_violations}
    if credit_actual != credit_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (paired revenue credit forms)")
        print(f"  expected: {sorted(credit_expected)}")
        print(f"  actual:   {sorted(credit_actual)}")
        return False

    credit_bypass_source = """\
interface LocalCredit {
    function consumeCredit(address, bytes32, bytes32, uint256) external returns (bool);
}
contract DerivedCredit is PairedRevenueCreditLedger {}
contract CreditBypassProbe {
    mapping(address => IPairedRevenueCreditLedger) internal credits;
    function mapped(address key) external {
        credits[key].recordCredit(key, bytes32(0), 1);
    }
    function derived() external {
        DerivedCredit deployed = new DerivedCredit();
    }
    function duplicate(LocalCredit local, address origin) external {
        local.consumeCredit(origin, bytes32(0), bytes32(0), 1);
    }
}
"""
    credit_bypass_violations = collect_from_source(
        credit_bypass_source,
        "contracts/CreditBypassProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    credit_bypass_expected = {
        (8, "IPairedRevenueCreditLedger.recordCredit", "member call"),
        (11, "PairedRevenueCreditLedger mutation surface", "production construction"),
        (14, "IPairedRevenueCreditLedger.consumeCredit", "member call"),
    }
    credit_bypass_actual = {(v.line, v.surface, v.shape) for v in credit_bypass_violations}
    if credit_bypass_actual != credit_bypass_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (paired credit bypass forms)")
        print(f"  expected: {sorted(credit_bypass_expected)}")
        print(f"  actual:   {sorted(credit_bypass_actual)}")
        return False

    descriptor_signature = next(
        signature
        for signature, surface in low_level_signatures.items()
        if surface == "IAsyncAdapterDescriptor.conforms"
    )
    descriptor_source = f'''\
import {{IAsyncAdapterDescriptor as ID}} from "./Descriptor.sol";
import * as Carry from "./Carry.sol";
contract DescriptorProbe {{
    ID internal descriptor;
    function run(address target, IAsyncExitLedger.Ticket calldata facts) external {{
        IAsyncAdapterDescriptor(target).conforms(target, facts);
        descriptor.conforms(target, facts);
        bytes memory a = abi.encodeCall(Carry.IAsyncAdapterDescriptor.conforms, (target, facts));
        bytes memory b = abi.encodeWithSignature("{descriptor_signature}", target, facts);
        bytes4 c = bytes4(keccak256("{descriptor_signature}"));
        function (address, IAsyncExitLedger.Ticket calldata) external view returns (bool) f = descriptor.conforms;
    }}
}}
'''
    descriptor_violations = collect_from_source(
        descriptor_source,
        "contracts/DescriptorProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    descriptor_expected = {
        (6, "IAsyncAdapterDescriptor.conforms", "typed cast call"),
        (7, "IAsyncAdapterDescriptor.conforms", "typed variable call"),
        (8, "IAsyncAdapterDescriptor.conforms", "ABI selector reference"),
        (9, "IAsyncAdapterDescriptor.conforms", "ABI signature literal"),
        (10, "IAsyncAdapterDescriptor.conforms", "keccak signature literal"),
        (11, "IAsyncAdapterDescriptor.conforms", "typed function reference"),
    }
    descriptor_actual = {(v.line, v.surface, v.shape) for v in descriptor_violations}
    if descriptor_actual != descriptor_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (descriptor consumption forms)")
        print(f"  expected: {sorted(descriptor_expected)}")
        print(f"  actual:   {sorted(descriptor_actual)}")
        return False

    inherited_source = """\
import {IKeeperExecutionReserveLedger as KeeperBase, IAsyncAdapterDescriptor as DescriptorBase} from "./Dormant.sol";
import * as Carry from "./Carry.sol";
interface AsyncAlias is Carry.IAsyncExitLedger {}
interface AsyncGrandchild is AsyncAlias {}
interface LiabilityAlias is ICuratorYieldLiabilityLedger {}
interface LiabilityGrandchild is LiabilityAlias {}
interface PendingAlias is PendingUserYieldLedger {}
interface PendingGrandchild is PendingAlias {}
interface KeeperAlias is KeeperBase {}
interface KeeperGrandchild is KeeperAlias {}
interface DescriptorAlias is DescriptorBase {}
interface DescriptorGrandchild is DescriptorAlias {}
contract InheritedProbe {
    AsyncGrandchild internal asyncLedger;
    LiabilityGrandchild internal liability;
    PendingGrandchild internal pending;
    KeeperGrandchild internal keeper;
    DescriptorGrandchild internal descriptor;
    function run(address target, IAsyncExitLedger.Ticket calldata facts) external {
        asyncLedger.settle(1);
        liability.recordFunding(1, funding, 1);
        pending.fundLot(bytes32(0), 1, 1, 2);
        keeper.debitExecution(bytes32(0), bytes32(0), 1);
        descriptor.conforms(target, facts);
    }
}
"""
    inherited_violations = collect_from_source(
        inherited_source,
        "contracts/InheritedProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    inherited_expected = {
        (20, "IAsyncExitLedger.settle", "typed variable call"),
        (21, "ICuratorYieldLiabilityLedger.recordFunding", "typed variable call"),
        (22, "PendingUserYieldLedger.fundLot", "typed variable call"),
        (23, "IKeeperExecutionReserveLedger.debitExecution", "typed variable call"),
        (24, "IAsyncAdapterDescriptor.conforms", "typed variable call"),
    }
    inherited_actual = {(v.line, v.surface, v.shape) for v in inherited_violations}
    if inherited_actual != inherited_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (inherited local interfaces)")
        print(f"  expected: {sorted(inherited_expected)}")
        print(f"  actual:   {sorted(inherited_actual)}")
        return False

    e1_source = """\
import {IPositionCarryExposureLedger as PE, PositionCarryExposureLedger as PL} from "./Position.sol";
contract E1Probe {
    PE internal exposure;
    function run(address target) external {
        PE(target).recordIncrement(bytes32(uint256(1)), 1, target, 2);
        exposure.recordRecovery(bytes32(uint256(2)), bytes32(uint256(1)), 1);
        bytes4 a = PE.recordIncrement.selector;
        bytes memory b = abi.encodeWithSignature("recordRecovery(bytes32,bytes32,uint256)", bytes32(uint256(2)), bytes32(uint256(1)), 1);
        PL deployed = new PL(address(this));
        bytes memory code = type(PL).creationCode;
    }
}
"""
    e1_violations = collect_from_source(
        e1_source,
        "contracts/E1Probe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    e1_expected = {
        (5, "IPositionCarryExposureLedger.recordIncrement", "typed cast call"),
        (6, "IPositionCarryExposureLedger.recordRecovery", "typed variable call"),
        (7, "IPositionCarryExposureLedger.recordIncrement", "ABI selector reference"),
        (8, "IPositionCarryExposureLedger.recordRecovery", "ABI signature literal"),
        (9, "PositionCarryExposureLedger mutation surface", "production construction"),
        (10, "PositionCarryExposureLedger mutation surface", "production creation-code reference"),
    }
    e1_actual = {(v.line, v.surface, v.shape) for v in e1_violations}
    if e1_actual != e1_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (E1 position exposure)")
        print(f"  expected: {sorted(e1_expected)}")
        print(f"  actual:   {sorted(e1_actual)}")
        return False

    # Every currently derived mutator must remain reachable by the raw-literal
    # recognizer, including overloaded common names such as `initialize`.
    exhaustive_lines = [
        f'bytes memory p{index} = abi.encodeWithSignature("{signature}");'
        for index, signature in enumerate(sorted(low_level_signatures))
    ]
    exhaustive_source = "contract ExhaustiveLowLevelProbe { function run() external {\n" \
        + "\n".join(exhaustive_lines) + "\n} }\n"
    exhaustive_violations = collect_from_source(
        exhaustive_source,
        "contracts/ExhaustiveLowLevelProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    exhaustive_expected = {
        (surface, "ABI signature literal") for surface in low_level_signatures.values()
    }
    exhaustive_actual = {(v.surface, v.shape) for v in exhaustive_violations}
    if (
        exhaustive_actual != exhaustive_expected
        or len(exhaustive_violations) != len(low_level_signatures)
    ):
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (exhaustive low-level literals)")
        print(f"  expected: {sorted(exhaustive_expected)}")
        print(f"  actual:   {sorted(exhaustive_actual)}")
        return False

    allowed = """\
interface IAllowed { function syncVault(address, uint256, uint256, uint256) external; }
contract Definition {
    string constant IGNORED_INHERITANCE = "interface Fake is IAsyncExitLedger {}";
    function recordPaidLenderYield(bytes32, bool, uint256) external {}
    function recordFunding(uint256) external {}
    function initialize(address) external {}
    function fundLot(uint256) external {}
    function claimMatured(address) external {}
    function recordContribution(uint256) external {}
    function recordWithdrawal(uint256) external {}
    function debitExecution(uint256) external {}
    function conforms(uint256) external view returns (bool) { return false; }
    function run(Definition unrelated) external {
        unrelated.recordFunding(1);
        unrelated.initialize(address(this));
        unrelated.fundLot(1);
        unrelated.claimMatured(address(this));
        unrelated.recordContribution(1);
        unrelated.recordWithdrawal(1);
        unrelated.debitExecution(1);
        unrelated.conforms(1);
        bytes memory raw = abi.encodeWithSignature("initialize(uint256)", 1);
        bytes memory wrong = abi.encodeWithSignature("debitExecution(uint256)", 1);
        bytes memory alsoWrong = abi.encodeWithSignature("conforms(uint256)", 1);
    }
}
"""
    for rel in ("contracts/interfaces/IAllowed.sol", "contracts/CuratorRateIndex.sol"):
        if collect_from_source(
            allowed,
            rel,
            async_mutation_names,
            liability_mutation_names,
            pending_mutation_names,
            keeper_mutation_names,
            credit_mutation_names,
            descriptor_consumption_names,
            low_level_signatures,
        ):
            print(f"CARRY DORMANT BOUNDARY SELF-TEST: FAIL (declaration reported in {rel})")
            return False

    recovery_source = """\
contract BridgeRecoveryProbe {
    IBridgeRecoveryLedger internal ledger;
    function run(address target) external {
        IBridgeRecoveryLedger(target).initialize(target, target);
        ledger.recordBridgeDebit(bytes32(0), 1, false);
        bytes memory a = abi.encodeCall(IBridgeRecoveryLedger.recordBridgeOwnershipChange, (bytes32(0), target, 1, 1));
        bytes memory b = abi.encodeWithSignature("recordBridgeRecoveryFunding(bytes32,(uint256,uint256)[],uint256)", bytes32(0), allocations, 1);
        ledger.recordSourceBridgeRecoveryFunding(bytes32(0), bytes32(0), 1);
        bytes memory c = abi.encodeCall(IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding, (bytes32(0), bytes32(0), 1));
        bytes memory d = abi.encodeWithSignature("recordSourceBridgeRecoveryFunding(bytes32,bytes32,uint256)", bytes32(0), bytes32(0), 1);
        bytes memory e = abi.encodeWithSignature("initialize(address,address)", target, target);
        BridgeRecoveryLedger implementation = new BridgeRecoveryLedger();
        bytes memory code = type(BridgeRecoveryLedger).creationCode;
    }
}
"""
    recovery_violations = collect_from_source(
        recovery_source,
        "contracts/BridgeRecoveryProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    recovery_expected = {
        (4, "IBridgeRecoveryLedger.initialize", "typed cast call"),
        (5, "IBridgeRecoveryLedger.recordBridgeDebit", "member call"),
        (6, "IBridgeRecoveryLedger.recordBridgeOwnershipChange", "ABI selector reference"),
        (6, "IBridgeRecoveryLedger.recordBridgeOwnershipChange", "function reference"),
        (7, "IBridgeRecoveryLedger.recordBridgeRecoveryFunding", "ABI signature literal"),
        (8, "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding", "member call"),
        (9, "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding", "ABI selector reference"),
        (9, "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding", "function reference"),
        (10, "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding", "ABI signature literal"),
        (11, "ILenderYieldAllocationLedger.initialize", "ABI signature literal"),
        (12, "BridgeRecoveryLedger mutation surface", "production construction"),
        (13, "BridgeRecoveryLedger mutation surface", "production creation-code reference"),
    }
    recovery_actual = {(v.line, v.surface, v.shape) for v in recovery_violations}
    if recovery_actual != recovery_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (bridge recovery forms)")
        print(f"  expected: {sorted(recovery_expected)}")
        print(f"  actual:   {sorted(recovery_actual)}")
        return False

    if recovery_custody_offsets("contract Probe { function payout(IERC20 token) external { token.transfer(msg.sender, 1); } }") == []:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (recovery custody negative control)")
        return False
    if recovery_custody_offsets('contract Probe { string constant s = "token.transfer(to, 1)"; // payable\n }'):
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (recovery custody comment/string control)")
        return False

    # BO1 permits only the three exact production call sites. In particular,
    # recovery funding remains dormant even when attempted from escrow.
    for rel in (
        "contracts/CuratorVaultFactory.sol",
        "contracts/vaults/CuratorBondEscrow.sol",
        "contracts/Other.sol",
    ):
        probe = """contract Probe {
    IBridgeRecoveryLedger ledger;
    function run(address vault, IBridgeRecoveryLedger.FundingAllocation[] calldata allocations) external {
        ledger.initialize(vault, address(this));
        ledger.recordBridgeOwnershipChange(bytes32(uint256(1)), vault, 1, 1);
        ledger.recordBridgeDebit(bytes32(uint256(2)), 1, false);
        ledger.recordBridgeRecoveryFunding(bytes32(uint256(3)), allocations, 1);
        ledger.recordSourceBridgeRecoveryFunding(bytes32(uint256(4)), bytes32(uint256(5)), 1);
    }
}
"""
        violations = collect_from_source(
            probe, rel, async_mutation_names, liability_mutation_names,
            pending_mutation_names, keeper_mutation_names, credit_mutation_names,
            descriptor_consumption_names, low_level_signatures,
        )
        actual_surfaces = {v.surface for v in violations if v.surface.startswith("IBridgeRecoveryLedger.")}
        expected_surfaces = {
            "IBridgeRecoveryLedger.initialize",
            "IBridgeRecoveryLedger.recordBridgeOwnershipChange",
            "IBridgeRecoveryLedger.recordBridgeDebit",
            "IBridgeRecoveryLedger.recordBridgeRecoveryFunding",
            "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding",
        }
        if actual_surfaces != expected_surfaces:
            print(f"CARRY DORMANT BOUNDARY SELF-TEST: FAIL (BO1 scope {rel})")
            print(f"  expected: {sorted(expected_surfaces)}")
            print(f"  actual:   {sorted(actual_surfaces)}")
            return False

    # A second invocation in an unrelated function of the very same allowed
    # escrow file must fail; file-level surface exemptions are insufficient.
    escrow_rel = "contracts/vaults/CuratorBondEscrow.sol"
    escrow_source = (REPO / escrow_rel).read_text(encoding="utf-8")
    if bo1_approved_lines(escrow_source, escrow_rel)[1]:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (current BO1 callsites)")
        return False
    duplicate = escrow_source[:escrow_source.rfind("}")] + (
        "function rogue() external { bridgeRecoveryLedger.recordBridgeDebit(bytes32(0), 0, false); }\n}"
    )
    _, duplicate_violations = bo1_approved_lines(duplicate, escrow_rel)
    if not any(v.surface == "IBridgeRecoveryLedger.recordBridgeDebit" for v in duplicate_violations):
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (same-file duplicate BO1 debit)")
        return False

    work_root_signatures = {
        signature: surface
        for signature, surface in low_level_signatures.items()
        if surface.startswith("IKeeperWorkRootLedger.")
    }
    if len(work_root_signatures) != len(interface_mutators(
        WORK_ROOT_INTERFACE.read_text(encoding="utf-8"), "IKeeperWorkRootLedger"
    )):
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (keeper work root ABI coverage)")
        return False
    work_root_lines = [
        "contract WorkRootProbe {",
        "    IKeeperWorkRootLedger internal ledger;",
        "    function run(address target) external {",
    ]
    work_root_expected: set[tuple[int, str, str]] = set()

    def work_root_case(source_line: str, surface: str, shape: str) -> None:
        work_root_expected.add((len(work_root_lines) + 1, surface, shape))
        work_root_lines.append(source_line)

    for signature, surface in sorted(work_root_signatures.items()):
        name = surface.rsplit(".", 1)[1]
        work_root_case(f"        IKeeperWorkRootLedger(target).{name}();", surface, "typed cast call")
        work_root_case(
            f'        abi.encodeWithSignature("{signature}");', surface, "ABI signature literal"
        )
    work_root_case("        ledger.recordPayment();", "IKeeperWorkRootLedger.recordPayment", "typed variable call")
    work_root_case(
        "        bytes4 selector = IKeeperWorkRootLedger.lockFinalize.selector;",
        "IKeeperWorkRootLedger.lockFinalize", "ABI selector reference"
    )
    work_root_case(
        "        KeeperWorkRootLedger deployed = new KeeperWorkRootLedger(target);",
        "KeeperWorkRootLedger mutation surface", "production construction"
    )
    work_root_case(
        "        bytes memory code = type(KeeperWorkRootLedger).creationCode;",
        "KeeperWorkRootLedger mutation surface", "production creation-code reference"
    )
    work_root_lines.extend([
        "        ledger.actionKey(bytes32(0), 0, 0);",
        '        string memory ignored = "ledger.createRoot()";',
        "        // ledger.fundSupplement();",
        "    }",
        "}",
    ])
    work_root_violations = collect_from_source(
        "\n".join(work_root_lines) + "\n",
        "contracts/WorkRootProbe.sol",
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    work_root_actual = {(v.line, v.surface, v.shape) for v in work_root_violations}
    if work_root_actual != work_root_expected:
        print("CARRY DORMANT BOUNDARY SELF-TEST: FAIL (keeper work root forms)")
        print(f"  expected: {sorted(work_root_expected)}")
        print(f"  actual:   {sorted(work_root_actual)}")
        return False

    for path in (
        ALLOCATION_INTERFACE,
        ALLOCATION_CONTRACT,
        POSITION_INTERFACE,
        POSITION_CONTRACT,
        RECOVERY_INTERFACE,
        RECOVERY_CONTRACT,
        WORK_ROOT_INTERFACE,
        WORK_ROOT_CONTRACT,
        DIRECT_BINDING_INTERFACE,
        DIRECT_FACTORY_CONTRACT,
        DIRECT_BINDING_CONTRACT,
        SYNC_FACTORY_CONTRACT,
        SYNC_TERMINAL_CONTRACT,
        SCHEDULED_INTERFACE,
        SCHEDULED_FACTORY_CONTRACT,
        SCHEDULED_TERMINAL_CONTRACT,
        STREAMING_INTERFACE,
        STREAMING_FACTORY_CONTRACT,
        STREAMING_TERMINAL_CONTRACT,
        AUCTION_INTERFACE,
        AUCTION_FACTORY_CONTRACT,
        AUCTION_TERMINAL_CONTRACT,
        INTERMEDIATE_INTERFACE,
        INTERMEDIATE_FACTORY_CONTRACT,
        INTERMEDIATE_TERMINAL_CONTRACT,
        CANCELLABLE_INTERFACE,
        CANCELLABLE_FACTORY_CONTRACT,
        CANCELLABLE_TERMINAL_CONTRACT,
        PUSH_INTERFACE,
        PUSH_FACTORY_CONTRACT,
        PUSH_TERMINAL_CONTRACT,
    ):
        rel = str(path.relative_to(REPO))
        if collect_from_source(
            path.read_text(encoding="utf-8"),
            rel,
            async_mutation_names,
            liability_mutation_names,
            pending_mutation_names,
            keeper_mutation_names,
            credit_mutation_names,
            descriptor_consumption_names,
            low_level_signatures,
        ):
            print(f"CARRY DORMANT BOUNDARY SELF-TEST: FAIL (defining source reported in {rel})")
            return False

    activation_count = (
        len(expected)
        + len(alias_expected)
        + len(namespace_expected)
        + len(stage5_expected)
        + len(stage5_alias_expected)
        + len(stage5_low_level_expected)
        + len(indirection_expected)
        + len(allocation_expected)
        + len(direct_family_expected)
        + len(synchronous_family_expected)
        + len(scheduled_family_expected)
        + len(streaming_family_expected)
        + len(auction_family_expected)
        + len(intermediate_family_expected)
        + len(cancellable_family_expected)
        + len(push_family_expected)
        + len(stage6_expected)
        + len(credit_expected)
        + len(credit_bypass_expected)
        + len(descriptor_expected)
        + len(inherited_expected)
        + len(e1_expected)
        + len(exhaustive_expected)
        + len(recovery_expected)
        + len(work_root_expected)
    )
    print(
        "CARRY DORMANT BOUNDARY SELF-TEST: OK "
        f"({activation_count} activation shapes; declarations/comments/strings ignored)"
    )
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="exercise the embedded positive/negative fixture")
    args = parser.parse_args()

    try:
        async_src = ASYNC_INTERFACE.read_text(encoding="utf-8")
        liability_src = LIABILITY_INTERFACE.read_text(encoding="utf-8")
        pending_src = PENDING_CONTRACT.read_text(encoding="utf-8")
        carry_src = CARRY_INTERFACE.read_text(encoding="utf-8")
        keeper_src = KEEPER_INTERFACE.read_text(encoding="utf-8")
        work_root_src = WORK_ROOT_INTERFACE.read_text(encoding="utf-8")
        credit_src = CREDIT_INTERFACE.read_text(encoding="utf-8")
        allocation_src = ALLOCATION_INTERFACE.read_text(encoding="utf-8")
        position_src = POSITION_INTERFACE.read_text(encoding="utf-8")
        direct_factory_src = DIRECT_FACTORY_CONTRACT.read_text(encoding="utf-8")
        sync_factory_src = SYNC_FACTORY_CONTRACT.read_text(encoding="utf-8")
        scheduled_interface_src = SCHEDULED_INTERFACE.read_text(encoding="utf-8")
        scheduled_factory_src = SCHEDULED_FACTORY_CONTRACT.read_text(encoding="utf-8")
        streaming_interface_src = STREAMING_INTERFACE.read_text(encoding="utf-8")
        streaming_factory_src = STREAMING_FACTORY_CONTRACT.read_text(encoding="utf-8")
        auction_interface_src = AUCTION_INTERFACE.read_text(encoding="utf-8")
        auction_factory_src = AUCTION_FACTORY_CONTRACT.read_text(encoding="utf-8")
        intermediate_interface_src = INTERMEDIATE_INTERFACE.read_text(encoding="utf-8")
        intermediate_factory_src = INTERMEDIATE_FACTORY_CONTRACT.read_text(encoding="utf-8")
        cancellable_interface_src = CANCELLABLE_INTERFACE.read_text(encoding="utf-8")
        cancellable_factory_src = CANCELLABLE_FACTORY_CONTRACT.read_text(encoding="utf-8")
        push_interface_src = PUSH_INTERFACE.read_text(encoding="utf-8")
        push_factory_src = PUSH_FACTORY_CONTRACT.read_text(encoding="utf-8")
        descriptor_src = DESCRIPTOR_INTERFACE.read_text(encoding="utf-8")
        async_mutation_names = interface_mutators(async_src, "IAsyncExitLedger")
        liability_mutation_names = interface_mutators(liability_src, "ICuratorYieldLiabilityLedger")
        pending_mutation_names = concrete_mutators(pending_src, "PendingUserYieldLedger")
        keeper_mutation_names = interface_mutators(keeper_src, "IKeeperExecutionReserveLedger")
        work_root_mutation_names = interface_mutators(work_root_src, "IKeeperWorkRootLedger")
        credit_mutation_names = interface_mutators(credit_src, "IPairedRevenueCreditLedger")
        allocation_mutation_names = interface_mutators(
            allocation_src, "ILenderYieldAllocationLedger"
        )
        position_mutation_names = interface_mutators(
            position_src, "IPositionCarryExposureLedger"
        )
        direct_factory_mutation_names = concrete_mutators(
            direct_factory_src, "DirectVenueFamilyFactory"
        )
        sync_factory_mutation_names = concrete_mutators(
            sync_factory_src, "SynchronousTerminal4626Factory"
        )
        scheduled_interface_mutation_names = interface_mutators(
            scheduled_interface_src, "IScheduledOneShot4626"
        )
        scheduled_factory_mutation_names = concrete_mutators(
            scheduled_factory_src, "ScheduledOneShot4626Factory"
        )
        streaming_interface_mutation_names = interface_mutators(
            streaming_interface_src, "IStreamingClaim4626"
        )
        streaming_factory_mutation_names = concrete_mutators(
            streaming_factory_src, "StreamingClaim4626Factory"
        )
        auction_interface_mutation_names = interface_mutators(
            auction_interface_src, "IAuctionStreaming4626"
        )
        auction_factory_mutation_names = concrete_mutators(
            auction_factory_src, "AuctionStreaming4626Factory"
        )
        intermediate_interface_mutation_names = interface_mutators(
            intermediate_interface_src, "IIntermediateSettlement4626"
        )
        intermediate_factory_mutation_names = concrete_mutators(
            intermediate_factory_src, "IntermediateSettlement4626Factory"
        )
        cancellable_interface_mutation_names = interface_mutators(
            cancellable_interface_src, "ICancellableStreaming4626"
        )
        cancellable_factory_mutation_names = concrete_mutators(
            cancellable_factory_src, "CancellableStreaming4626Factory"
        )
        push_interface_mutation_names = interface_mutators(
            push_interface_src, "IPushStreaming4626"
        )
        push_factory_mutation_names = concrete_mutators(
            push_factory_src, "PushStreaming4626Factory"
        )
        descriptor_consumption_names = {"conforms"}
        low_level_signatures = {
            "recordConvertedReward(address,uint256,uint64,uint64)": "CuratorCarryLedger.recordConvertedReward",
            "recordPaidLenderYield(bytes32,bool,uint256)": "SacrificeLedger.recordPaidLenderYield",
            "consumePaidLenderYield(address,bytes32,bool,uint256)": "SacrificeLedger.consumePaidLenderYield",
            "recordBridgeOwnershipChange(bytes32,address,uint256,uint256)": "IBridgeRecoveryLedger.recordBridgeOwnershipChange",
            "recordBridgeDebit(bytes32,uint256,bool)": "IBridgeRecoveryLedger.recordBridgeDebit",
            "recordBridgeRecoveryFunding(bytes32,(uint256,uint256)[],uint256)": "IBridgeRecoveryLedger.recordBridgeRecoveryFunding",
            "recordSourceBridgeRecoveryFunding(bytes32,bytes32,uint256)": "IBridgeRecoveryLedger.recordSourceBridgeRecoveryFunding",
            "initialize(address,address)": "IBridgeRecoveryLedger.initialize",
            **{
                signature: f"IAsyncExitLedger.{name}"
                for signature, name in mutator_signatures(async_src, async_mutation_names).items()
            },
            **{
                signature: f"ICuratorYieldLiabilityLedger.{name}"
                for signature, name in mutator_signatures(
                    liability_src, liability_mutation_names, (carry_src,)
                ).items()
            },
            **{
                signature: f"PendingUserYieldLedger.{name}"
                for signature, name in mutator_signatures(pending_src, pending_mutation_names).items()
            },
            **{
                signature: f"IKeeperExecutionReserveLedger.{name}"
                for signature, name in mutator_signatures(keeper_src, keeper_mutation_names).items()
            },
            **{
                signature: f"IKeeperWorkRootLedger.{name}"
                for signature, name in mutator_signatures(work_root_src, work_root_mutation_names).items()
            },
            **{
                signature: f"IPairedRevenueCreditLedger.{name}"
                for signature, name in mutator_signatures(credit_src, credit_mutation_names).items()
            },
            **{
                signature: f"ILenderYieldAllocationLedger.{name}"
                for signature, name in mutator_signatures(
                    allocation_src, allocation_mutation_names
                ).items()
            },
            **{
                signature: f"IPositionCarryExposureLedger.{name}"
                for signature, name in mutator_signatures(
                    position_src, position_mutation_names
                ).items()
            },
            **{
                signature: f"DirectVenueFamilyFactory.{name}"
                for signature, name in mutator_signatures(
                    direct_factory_src, direct_factory_mutation_names
                ).items()
            },
            **{
                signature: f"SynchronousTerminal4626Factory.{name}"
                for signature, name in mutator_signatures(
                    sync_factory_src, sync_factory_mutation_names
                ).items()
            },
            **{
                signature: f"IStreamingClaim4626.{name}"
                for signature, name in mutator_signatures(
                    streaming_interface_src, streaming_interface_mutation_names
                ).items()
            },
            **{
                signature: f"StreamingClaim4626Factory.{name}"
                for signature, name in mutator_signatures(
                    streaming_factory_src, streaming_factory_mutation_names
                ).items()
            },
            **{
                signature: f"IScheduledOneShot4626.{name}"
                for signature, name in mutator_signatures(
                    scheduled_interface_src, scheduled_interface_mutation_names
                ).items()
            },
            **{
                signature: f"ScheduledOneShot4626Factory.{name}"
                for signature, name in mutator_signatures(
                    scheduled_factory_src, scheduled_factory_mutation_names
                ).items()
            },
            **{
                signature: f"IAuctionStreaming4626.{name}"
                for signature, name in mutator_signatures(
                    auction_interface_src, auction_interface_mutation_names
                ).items()
            },
            **{
                signature: f"AuctionStreaming4626Factory.{name}"
                for signature, name in mutator_signatures(
                    auction_factory_src, auction_factory_mutation_names
                ).items()
            },
            **{
                signature: f"IIntermediateSettlement4626.{name}"
                for signature, name in mutator_signatures(
                    intermediate_interface_src, intermediate_interface_mutation_names
                ).items()
            },
            **{
                signature: f"IntermediateSettlement4626Factory.{name}"
                for signature, name in mutator_signatures(
                    intermediate_factory_src, intermediate_factory_mutation_names
                ).items()
            },
            **{
                signature: f"ICancellableStreaming4626.{name}"
                for signature, name in mutator_signatures(
                    cancellable_interface_src, cancellable_interface_mutation_names
                ).items()
            },
            **{
                signature: f"CancellableStreaming4626Factory.{name}"
                for signature, name in mutator_signatures(
                    cancellable_factory_src, cancellable_factory_mutation_names
                ).items()
            },
            **{
                signature: f"IPushStreaming4626.{name}"
                for signature, name in mutator_signatures(
                    push_interface_src, push_interface_mutation_names
                ).items()
            },
            **{
                signature: f"PushStreaming4626Factory.{name}"
                for signature, name in mutator_signatures(
                    push_factory_src, push_factory_mutation_names
                ).items()
            },
            **{
                signature: f"IAsyncAdapterDescriptor.{name}"
                for signature, name in mutator_signatures(
                    descriptor_src, descriptor_consumption_names, (async_src,)
                ).items()
            },
        }
        # Several family factories intentionally share this exact ABI. Keep
        # the historical scheduled-family label for receiver-free signatures;
        # canonical typed calls still receive their specific family label.
        low_level_signatures["createTerminal(address,address,address)"] = (
            "ScheduledOneShot4626Factory.createTerminal"
        )
        low_level_signatures["requestExit(uint256,uint256)"] = (
            "IScheduledOneShot4626.requestExit"
        )
        # Pull-streaming and cancellable-streaming deliberately share this
        # selector. Preserve the original generic streaming label for
        # receiver-free and local ABI-compatible uses; canonical typed calls
        # retain their family-specific label.
        low_level_signatures["progressExit()"] = "IStreamingClaim4626.progressExit"
        # The push-streaming family deliberately shares requestExit with the
        # other request families. Canonical typed calls keep the push label;
        # receiver-free signature forms retain the historical generic label.
        low_level_signatures["checkpointExit()"] = "IPushStreaming4626.checkpointExit"
    except (OSError, ValueError) as exc:
        print(f"CARRY DORMANT BOUNDARY: TOOLING ERROR: {exc}", file=sys.stderr)
        return 2

    if args.self_test:
        return 0 if self_test(
            async_mutation_names,
            liability_mutation_names,
            pending_mutation_names,
            keeper_mutation_names,
            credit_mutation_names,
            descriptor_consumption_names,
            low_level_signatures,
        ) else 1

    violations = run_gate(
        async_mutation_names,
        liability_mutation_names,
        pending_mutation_names,
        keeper_mutation_names,
        credit_mutation_names,
        descriptor_consumption_names,
        low_level_signatures,
    )
    if violations:
        print("CARRY DORMANT BOUNDARY: FAIL")
        print("Production activation was introduced before the carry boundary was approved:\n")
        for violation in violations:
            print(f"  {violation.file}:{violation.line}: {violation.surface} ({violation.shape})")
        print("\nKeep these surfaces confined to tests, interfaces, and their defining contracts until activation review.")
        return 1

    print(
        "CARRY DORMANT BOUNDARY: OK "
        f"({len(EXACT_DORMANT_METHODS)} named endpoints + "
        f"{len(async_mutation_names)} async + {len(liability_mutation_names)} liability + "
        f"{len(pending_mutation_names)} pending + {len(keeper_mutation_names)} keeper + "
        f"{len(work_root_mutation_names)} keeper-work-root + "
        f"{len(credit_mutation_names)} paired-credit + "
        f"{len(allocation_mutation_names)} lender-allocation + "
        f"{len(position_mutation_names)} position-exposure + "
        f"{len(direct_factory_mutation_names)} direct-family-factory + "
        f"{len(sync_factory_mutation_names)} synchronous-terminal-factory + "
        f"{len(scheduled_factory_mutation_names)} scheduled-one-shot-factory + "
        f"{len(scheduled_interface_mutation_names)} scheduled-one-shot-terminal + "
        f"{len(streaming_factory_mutation_names)} streaming-claim-factory + "
        f"{len(streaming_interface_mutation_names)} streaming-claim-terminal + "
        f"{len(auction_factory_mutation_names)} auction-streaming-factory + "
        f"{len(auction_interface_mutation_names)} auction-streaming-terminal + "
        f"{len(intermediate_factory_mutation_names)} intermediate-settlement-factory + "
        f"{len(intermediate_interface_mutation_names)} intermediate-settlement-terminal + "
        f"{len(cancellable_factory_mutation_names)} cancellable-streaming-factory + "
        f"{len(cancellable_interface_mutation_names)} cancellable-streaming-terminal + "
        f"{len(push_factory_mutation_names)} push-streaming-factory + "
        f"{len(push_interface_mutation_names)} push-streaming-terminal + "
        f"{len(descriptor_consumption_names)} descriptor consumers dormant)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
