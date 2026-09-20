#!/usr/bin/env python3
"""Attribute raw storage slots from a `slots-<scenario>.jsonl` dump to declared
variables, using `forge inspect <C> storageLayout --json` outputs.

Inputs
  gas-audit/results/layouts/<Contract>.json   solc storageLayout
  gas-audit/results/slots-<scenario>.jsonl    one row per storage access
                                              (GasAttribution.slotsStop)

Candidate derivation
  plain        slot                             -> label
  mapping      keccak256(key32 || slot32)       -> value, for every key in the
                                                   scenario's key universe
  dyn array    keccak256(slot32) + i*elemSlots  -> element i (length at `slot`)
  struct       base + memberSlot                -> member
  recursion is bounded by MAX_DEPTH / index caps below.

Usage: python3 gas-audit/tools/slot_map.py <scenario> [more scenarios...]
"""

import json
import os
import sys
from collections import OrderedDict, defaultdict

from Crypto.Hash import keccak as _k

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
RES = os.path.join(ROOT, "gas-audit", "results")
LAY = os.path.join(RES, "layouts")

MAX_DEPTH = 4
ARR_IDX = 8  # dynamic-array indices to expand
MAX_CANDIDATES = 4_000_000


def keccak(b: bytes) -> bytes:
    h = _k.new(digest_bits=256)
    h.update(b)
    return h.digest()


def w(x: int) -> bytes:
    return x.to_bytes(32, "big")


def addr32(a: str) -> bytes:
    return bytes(12) + bytes.fromhex(a.lower().replace("0x", "").rjust(40, "0"))


def b32str(s: str) -> bytes:
    """solidity bytes32("WETH") = ascii left-aligned, right zero-padded."""
    return s.encode() + bytes(32 - len(s))


# --------------------------------------------------------------------------
# the scenario's key universe
# --------------------------------------------------------------------------
ACTORS = OrderedDict(
    [
        ("ALICE(owner)", "0x0000000000000000000000000000000000001111"),
        ("BOB", "0x0000000000000000000000000000000000002222"),
        ("KEEPER", "0x0000000000000000000000000000000000004444"),
        ("BIDDER", "0x0000000000000000000000000000000000005555"),
        ("PRIMER_BIDDER", "0x0000000000000000000000000000000000006666"),
        ("PRIMER_OWNER", "0x0000000000000000000000000000000000007777"),
        ("OWNER", "0x00000000000000000000000000000000000A11CE"),
        ("GOV", "0x0000000000000000000000000000000000000B0B"),
        ("FOUNDER", "0x000000000000000000000000000000000000F04D"),
        ("address(0)", "0x0000000000000000000000000000000000000000"),
    ]
)

DENOMS = ["WETH", "CDT", "MBRN", "USDC", "WBTC", "ATOM", "OSMO", "stETH", "wstETH"]

ROLES = ["MINTER_ROLE", "BURNER_ROLE", "PAUSER_ROLE", "DEFAULT_ADMIN_ROLE", "BLACKLIST_ROLE"]

# Slots that are NOT in any `storageLayout` because they are ERC-7201 / EIP-1967
# style namespaced constants.
KNOWN_SLOTS = {
    0x9B779B17422D0DF92223018B32B4D1FA46E071723D6817E2486D003BECC55F00: (
        "OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "
        '"openzeppelin.storage.ReentrancyGuard"'
    ),
    0x267719C7DA92AC2C1B8C4F34E8B7E4F9C0E0F4E3F8F0A7E2C4B6D8E0F2A4C6E8: ("unknown ERC-7201 namespace"),
}
_bb = bytes.fromhex


def composite_b32():
    """bytes32 keys built as keccak(abi.encode(...)) — position keys, asset keys."""
    out = []
    for pid in range(1, 5):
        for an, a in list(ACTORS.items()):
            out.append(("key(pid=%d,%s)" % (pid, an), keccak(w(pid) + addr32(a))))
            out.append(("key(%s,pid=%d)" % (an, pid), keccak(addr32(a) + w(pid))))
    for d in DENOMS[:4]:
        for pid in range(1, 5):
            out.append(('key(b32("%s"),%d)' % (d, pid), keccak(b32str(d) + w(pid))))
            out.append(('key(%d,b32("%s"))' % (pid, d), keccak(w(pid) + b32str(d))))
        for an, a in list(ACTORS.items())[:6]:
            out.append(('key(b32("%s"),%s)' % (d, an), keccak(b32str(d) + addr32(a))))
            out.append(('key(%s,b32("%s"))' % (an, d), keccak(addr32(a) + b32str(d))))
    return out


_COMPOSITE = None


def key_universe(keytype, addrbook):
    """Return [(pretty, bytes32)] for a solc key type."""
    global _COMPOSITE
    out = []
    if keytype == "t_address" or keytype.startswith("t_contract"):
        for name, a in ACTORS.items():
            out.append((name, addr32(a)))
        for name, a in addrbook.items():
            out.append((name, addr32(a)))
    elif keytype == "t_bytes32":
        for d in DENOMS:
            out.append(('b32("%s")' % d, b32str(d)))
        for i in range(0, 8):
            out.append((str(i), w(i)))
        # keccak-of-denom, in case a denom is hashed
        for d in DENOMS:
            out.append(('keccak("%s")' % d, keccak(d.encode())))
        for r in ROLES:
            out.append(("%s" % r, keccak(r.encode())))
        if _COMPOSITE is None:
            _COMPOSITE = composite_b32()
        out.extend(_COMPOSITE)
    elif keytype.startswith("t_uint") or keytype.startswith("t_int") or keytype == "t_bool":
        for i in range(0, 64):
            out.append((str(i), w(i)))
    elif keytype.startswith("t_enum"):
        for i in range(0, 8):
            out.append((str(i), w(i)))
    elif keytype == "t_string_memory_ptr" or keytype.startswith("t_string"):
        for d in DENOMS:
            out.append(('str("%s")' % d, None))  # dynamic key: keccak(bytes||slot)
    return out


def map_child(keybytes, base, keytype):
    if keytype.startswith("t_string") or keytype.startswith("t_bytes_"):
        return None
    return int.from_bytes(keccak(keybytes + w(base)), "big")


# --------------------------------------------------------------------------
# expansion
# --------------------------------------------------------------------------
def elem_slots(types, t):
    n = int(types[t]["numberOfBytes"])
    return max(1, (n + 31) // 32)


def expand(types, t, base, path, out, depth, addrbook, budget):
    if depth > MAX_DEPTH or budget[0] <= 0:
        return
    ty = types.get(t)
    if ty is None:
        return
    enc = ty["encoding"]

    if enc == "inplace":
        if "members" in ty:
            for m in ty["members"]:
                expand(
                    types,
                    m["type"],
                    base + int(m["slot"]),
                    "%s.%s" % (path, m["label"]),
                    out,
                    depth + 1,
                    addrbook,
                    budget,
                )
            return
        if "base" in ty:  # fixed-size array
            esz = elem_slots(types, ty["base"])
            n = int(ty["numberOfBytes"]) // (esz * 32)
            for i in range(min(n, 64)):
                expand(
                    types, ty["base"], base + i * esz, "%s[%d]" % (path, i), out, depth + 1, addrbook, budget
                )
            return
        _put(out, base, path, budget)
        return

    if enc == "mapping":
        kt, vt = ty["key"], ty["value"]
        _put(out, base, path + " <mapping base>", budget)
        for pretty, kb in key_universe(kt, addrbook):
            if kb is None:
                continue
            child = map_child(kb, base, kt)
            if child is None:
                continue
            expand(types, vt, child, "%s[%s]" % (path, pretty), out, depth + 1, addrbook, budget)
        return

    if enc == "dynamic_array":
        _put(out, base, path + ".length", budget)
        data = int.from_bytes(keccak(w(base)), "big")
        esz = elem_slots(types, ty["base"])
        for i in range(ARR_IDX):
            expand(
                types, ty["base"], data + i * esz, "%s[%d]" % (path, i), out, depth + 1, addrbook, budget
            )
        return

    if enc == "bytes":
        _put(out, base, path + " <bytes/string head>", budget)
        data = int.from_bytes(keccak(w(base)), "big")
        for i in range(4):
            _put(out, data + i, "%s <data+%d>" % (path, i), budget)
        return


def sstore_gas(cold, original, current, new):
    """EIP-2929 + EIP-2200 + EIP-3529 (Berlin/London), post-Shanghai constants.
    COLD_SLOAD 2100, WARM_ACCESS 100, SSTORE_SET 20000, SSTORE_RESET 5000-2100=2900,
    refund 4800 on clear, 19900/2800 on restore-to-original."""
    gas = 2100 if cold else 0
    refund = 0
    if current == new:
        gas += 100
    elif original == current:
        if original == 0:
            gas += 20000
        else:
            gas += 2900
            if new == 0:
                refund += 4800
    else:
        gas += 100
        if original != 0:
            if current == 0:
                refund -= 4800
            elif new == 0:
                refund += 4800
        if original == new:
            refund += 19900 if original == 0 else 2800
    return gas, refund


def _put(out, slot, path, budget):
    slot &= (1 << 256) - 1
    if slot not in out:
        out[slot] = path
        budget[0] -= 1


def build_candidates(layout, addrbook):
    out = {}
    budget = [MAX_CANDIDATES]
    types = layout["types"]
    for e in layout["storage"]:
        expand(types, e["type"], int(e["slot"]), e["label"], out, 0, addrbook, budget)
    return out


# --------------------------------------------------------------------------
def main(scenarios):
    layouts = {}
    for f in sorted(os.listdir(LAY)):
        if f.endswith(".json") and os.path.getsize(os.path.join(LAY, f)) > 2:
            layouts[f[:-5]] = json.load(open(os.path.join(LAY, f)))

    # label in the jsonl -> contract name whose layout applies
    LABEL2C = {
        "cdp": "Cdp",
        "engine": "LiquidationEngine",
        "liqQueue": "LiqQueue",
        "escrow": "LiquidationEscrow",
        "debt": "Debt",
        "collateral": "Collateral",
        "systemDiscounts": "SystemDiscounts",
        "disco": "LtvDisco",
        "weth": "MembraneToken",
        "cdt": "MembraneToken",
        "lqRegistry": "LqProfileRegistry",
        "tranchePotAdapter": "TranchePotAdapter",
        "transmuter": "Transmuter",
    }

    for scen in scenarios:
        path = os.path.join(RES, "slots-%s.jsonl" % scen)
        rows = [json.loads(l) for l in open(path) if l.strip()]
        addrbook = OrderedDict()
        for r in rows:
            addrbook.setdefault(r["label"], r["account"])

        cands = {}
        summary = []
        per_label = defaultdict(list)
        for r in rows:
            per_label[r["label"]].append(r)

        for label, rs in per_label.items():
            cname = LABEL2C.get(label)
            lay = layouts.get(cname) if cname else None
            if lay is None:
                summary.append((label, cname or "?", len(rs), 0, len(rs)))
                for r in rs:
                    r["var"] = "?NO-LAYOUT(%s)" % (cname or label)
                continue
            if label not in cands:
                cands[label] = build_candidates(lay, addrbook)
            c = cands[label]
            hit = 0
            for r in rs:
                s = int(r["slot"], 16)
                v = c.get(s) or KNOWN_SLOTS.get(s)
                r["var"] = v if v else "?"
                if v:
                    hit += 1
            summary.append((label, cname, len(rs), hit, len(rs) - hit))

        out = os.path.join(RES, "slots-%s.mapped.jsonl" % scen)
        with open(out, "w") as fh:
            for r in rows:
                fh.write(json.dumps(r) + "\n")

        print("\n=== %s  (%d accesses) -> %s" % (scen, len(rows), os.path.basename(out)))
        print("%-18s %-20s %6s %6s %6s" % ("label", "contract", "rows", "hit", "miss"))
        for label, cname, n, h, m in sorted(summary, key=lambda x: -x[2]):
            print("%-18s %-20s %6d %6d %6d" % (label, cname, n, h, m))

        # per-variable roll-up + EIP-2929/3529 gas model
        agg = OrderedDict()
        state = {}  # (account, slot) -> {"warm", "orig", "cur"}
        tot_gas = 0
        tot_ref = 0
        for r in rows:
            k = (r["label"], r["var"], r["slot"])
            a = agg.setdefault(
                k, {"cold": 0, "warm": 0, "w0x": 0, "wxy": 0, "wx0": 0, "noop": 0, "gas": 0, "ref": 0}
            )
            sk = (r["account"], r["slot"])
            st = state.get(sk)
            cold = st is None
            if cold:
                st = {"orig": int(r["prev"], 16), "cur": int(r["prev"], 16)}
                state[sk] = st
            new = int(r["new"], 16)
            if r["isWrite"]:
                g, ref = sstore_gas(cold, st["orig"], st["cur"], new)
                st["cur"] = new
                a["gas"] += g
                a["ref"] += ref
                tot_gas += g
                tot_ref += ref
                if r["prev"] == r["new"]:
                    a["noop"] += 1
                elif int(r["prev"], 16) == 0:
                    a["w0x"] += 1
                elif new == 0:
                    a["wx0"] += 1
                else:
                    a["wxy"] += 1
            else:
                g = 2100 if cold else 100
                a["gas"] += g
                tot_gas += g
                a["cold" if cold else "warm"] += 1
        rollup = os.path.join(RES, "slots-%s.rollup.tsv" % scen)
        with open(rollup, "w") as fh:
            fh.write("label\tvar\tslot\tcoldR\twarmR\tw0x\twxy\twx0\tnoop\tgas\trefund\n")
            for (label, var, slot), a in sorted(agg.items(), key=lambda kv: -kv[1]["gas"]):
                fh.write(
                    "%s\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n"
                    % (
                        label,
                        var,
                        slot,
                        a["cold"],
                        a["warm"],
                        a["w0x"],
                        a["wxy"],
                        a["wx0"],
                        a["noop"],
                        a["gas"],
                        a["ref"],
                    )
                )
        print(
            "rollup -> %s  (%d distinct (label,slot))  storageGas=%d modelledRefund=%d"
            % (os.path.basename(rollup), len(agg), tot_gas, tot_ref)
        )
        # per-contract roll-up
        by_c = OrderedDict()
        for (label, var, slot), a in agg.items():
            b = by_c.setdefault(label, {"gas": 0, "ref": 0, "slots": 0})
            b["gas"] += a["gas"]
            b["ref"] += a["ref"]
            b["slots"] += 1
        print("%-18s %8s %8s %6s" % ("contract", "stoGas", "refund", "slots"))
        for label, b in sorted(by_c.items(), key=lambda kv: -kv[1]["gas"]):
            print("%-18s %8d %8d %6d" % (label, b["gas"], b["ref"], b["slots"]))


if __name__ == "__main__":
    main(sys.argv[1:] or ["S2_bandBreach_steady"])
