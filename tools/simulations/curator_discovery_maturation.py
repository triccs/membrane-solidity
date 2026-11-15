#!/usr/bin/env python3
"""Deterministic comparison of immediate and maturing discovery AUM.

The model is deliberately narrow. Exact AUM changes immediately, while only
the discovery weight used by cheapest-depth rate discovery is allowed to
mature. All arithmetic is integer-only and mirrors the 0.1 percentage-point
band floor plus the partial final band used by CuratorRateIndex.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable


WAD = 10**18
BPS_RATE_WAD = 10**14
BAND_WIDTH_WAD = 10**15  # 0.1 percentage point = 10 bp.
BPS = 10_000
DISCOVERY_BPS = 900
YEAR_SECONDS = 365 * 24 * 60 * 60
DAY = 24 * 60 * 60
AUM_ATOMS = WAD
BASELINE_SYSTEM_AUM_CDT = 100_000_000
MAX_HORIZON_SECONDS = 7 * DAY

HOLDING_TIMES = (
    ("1s", 1),
    ("1m", 60),
    ("1h", 60 * 60),
    ("6h", 6 * 60 * 60),
    ("12h", 12 * 60 * 60),
    ("1d", DAY),
    ("3d", 3 * DAY),
    ("7d", 7 * DAY),
)
MATURATION_HORIZONS = (
    ("1h", 60 * 60),
    ("6h", 6 * 60 * 60),
    ("12h", 12 * 60 * 60),
    ("1d", DAY),
    ("3d", 3 * DAY),
    ("7d", 7 * DAY),
)
ATTACK_PCTS = (1, 5, 10, 25, 50, 100)
NEW_AUM_EARNING_PCTS = (0, 25, 50, 100)
DECLARED_APR_PCTS = (1, 5, 10)
EXPECTED_ROWS = (
    len(HOLDING_TIMES)
    * len(MATURATION_HORIZONS)
    * len(ATTACK_PCTS)
    * 2
    * len(NEW_AUM_EARNING_PCTS)
    * len(DECLARED_APR_PCTS)
)


@dataclass(frozen=True)
class Vault:
    name: str
    exact_aum: int
    discovery_aum: int
    rate_wad: int


@dataclass
class DiscoveryAccount:
    """Small state model used to check debit ordering and the AUM cap."""

    exact_aum: int
    incumbent_discovery_aum: int
    promoted_aum: int = 0
    pending_aum: int = 0

    @property
    def discovery_aum(self) -> int:
        return self.incumbent_discovery_aum + self.promoted_aum

    def deposit(self, amount: int) -> None:
        assert amount >= 0
        self.exact_aum += amount
        self.pending_aum += amount

    def promote(self, amount: int) -> None:
        assert 0 <= amount <= self.pending_aum
        self.pending_aum -= amount
        self.promoted_aum += amount
        assert self.discovery_aum <= self.exact_aum

    def withdraw(self, amount: int) -> tuple[int, int, int]:
        assert 0 <= amount <= self.exact_aum
        remaining = amount
        from_pending = min(self.pending_aum, remaining)
        self.pending_aum -= from_pending
        remaining -= from_pending

        from_promoted = min(self.promoted_aum, remaining)
        self.promoted_aum -= from_promoted
        remaining -= from_promoted

        from_incumbent = min(self.incumbent_discovery_aum, remaining)
        self.incumbent_discovery_aum -= from_incumbent
        remaining -= from_incumbent
        assert remaining == 0

        self.exact_aum -= amount
        assert self.discovery_aum <= self.exact_aum
        return from_pending, from_promoted, from_incumbent


def cdt(value: int) -> int:
    return value * AUM_ATOMS


def pct_rate(value: int) -> int:
    return value * WAD // 100


BASELINE_VAULTS = (
    Vault("low", cdt(4_000_000), cdt(4_000_000), pct_rate(1)),
    Vault("lower-mid", cdt(4_000_000), cdt(4_000_000), pct_rate(3)),
    Vault("high", cdt(10_000_000), cdt(10_000_000), pct_rate(8)),
    Vault("upper", cdt(82_000_000), cdt(82_000_000), pct_rate(12)),
)


def band_floor(rate_wad: int) -> int:
    return (rate_wad // BAND_WIDTH_WAD) * BAND_WIDTH_WAD


def mature_amount(amount: int, elapsed: int, horizon: int) -> int:
    assert amount >= 0 and elapsed >= 0
    assert 0 < horizon <= MAX_HORIZON_SECONDS
    return amount * min(elapsed, horizon) // horizon


def blended_rate_sensitivity(
    incumbent_aum: int,
    incumbent_rate_wad: int,
    new_aum: int,
    new_aum_earning_pct: int,
) -> int:
    """Return the assumed ending-AUM blended APR, floored to a fixed band.

    This is a sensitivity input, not a model of payment construction, gain
    recognition, settlement cadence, or prior open-cycle exposure.
    """
    assert 0 <= new_aum_earning_pct <= 100
    numerator = incumbent_rate_wad * (
        incumbent_aum * 100 + new_aum * new_aum_earning_pct
    )
    denominator = (incumbent_aum + new_aum) * 100
    return band_floor(numerator // denominator)


def avoidance_rate(vaults: Iterable[Vault]) -> tuple[int, int, int]:
    """Cheapest-9% weighted rate with exact partial-boundary consumption."""
    eligible = [v for v in vaults if v.discovery_aum > 0]
    total = sum(v.discovery_aum for v in eligible)
    selected = total * DISCOVERY_BPS // BPS
    if selected == 0:
        return 0, 0, 0

    remaining = selected
    weighted_band_numerator = 0
    boundary_rate = 0
    for vault in sorted(eligible, key=lambda item: (band_floor(item.rate_wad), item.name)):
        take = min(remaining, vault.discovery_aum)
        band = band_floor(vault.rate_wad) // BAND_WIDTH_WAD
        weighted_band_numerator += band * take
        remaining -= take
        if take:
            boundary_rate = band * BAND_WIDTH_WAD
        if remaining == 0:
            break
    assert remaining == 0
    return weighted_band_numerator * BAND_WIDTH_WAD // selected, selected, boundary_rate


def replace_target(
    target_name: str,
    exact_delta: int,
    discovery_delta: int,
    target_rate_wad: int,
) -> tuple[Vault, ...]:
    replaced: list[Vault] = []
    for vault in BASELINE_VAULTS:
        if vault.name == target_name:
            replaced.append(
                Vault(
                    vault.name,
                    vault.exact_aum + exact_delta,
                    vault.discovery_aum + discovery_delta,
                    target_rate_wad,
                )
            )
        else:
            replaced.append(vault)
    assert all(vault.discovery_aum <= vault.exact_aum for vault in replaced)
    return tuple(replaced)


def gross_incremental_obligation_atoms(
    attack_aum: int, declared_apr_pct: int, holding_seconds: int
) -> int:
    return attack_aum * declared_apr_pct * holding_seconds // (100 * YEAR_SECONDS)


def decimal_ratio(numerator: int, denominator: int, places: int = 6) -> str:
    sign = "-" if numerator < 0 else ""
    numerator = abs(numerator)
    scale = 10**places
    scaled = numerator * scale // denominator
    whole, fractional = divmod(scaled, scale)
    return f"{sign}{whole}.{fractional:0{places}d}"


def rate_bps(rate_wad: int) -> str:
    return decimal_ratio(rate_wad, BPS_RATE_WAD)


def amount_cdt(amount_atoms: int) -> str:
    return decimal_ratio(amount_atoms, AUM_ATOMS)


def maturation_fraction(amount: int, matured: int) -> str:
    return decimal_ratio(matured, amount)


CSV_FIELDS = (
    "direction",
    "holding_label",
    "holding_seconds",
    "horizon_label",
    "horizon_seconds",
    "attack_pct_of_baseline",
    "attack_aum_cdt",
    "new_aum_earning_pct",
    "declared_apr_pct",
    "matured_attack_aum_cdt",
    "maturation_fraction",
    "baseline_avoidance_bps",
    "immediate_stale_avoidance_bps",
    "matured_stale_avoidance_bps",
    "blended_rekey_avoidance_bps",
    "immediate_shift_bps",
    "matured_shift_bps",
    "blended_rekey_shift_bps",
    "blended_target_rate_bps",
    "matured_selected_aum_cdt",
    "blended_rekey_selected_aum_cdt",
    "matured_boundary_rate_bps",
    "blended_rekey_boundary_rate_bps",
    "gross_incremental_protocol_obligation_cdt",
)


def generate_rows() -> list[dict[str, str | int]]:
    baseline, _, _ = avoidance_rate(BASELINE_VAULTS)
    rows: list[dict[str, str | int]] = []
    baseline_atoms = cdt(BASELINE_SYSTEM_AUM_CDT)

    for direction, target_name in (("downward-low", "low"), ("upward-high", "high")):
        target = next(v for v in BASELINE_VAULTS if v.name == target_name)
        for holding_label, holding_seconds in HOLDING_TIMES:
            for horizon_label, horizon_seconds in MATURATION_HORIZONS:
                for attack_pct in ATTACK_PCTS:
                    attack_aum = baseline_atoms * attack_pct // 100
                    matured = mature_amount(attack_aum, holding_seconds, horizon_seconds)

                    immediate, _, _ = avoidance_rate(
                        replace_target(target_name, attack_aum, attack_aum, target.rate_wad)
                    )
                    matured_stale, matured_selected, matured_boundary = avoidance_rate(
                        replace_target(target_name, attack_aum, matured, target.rate_wad)
                    )

                    for earning_pct in NEW_AUM_EARNING_PCTS:
                        blended_rate = blended_rate_sensitivity(
                            target.exact_aum,
                            target.rate_wad,
                            attack_aum,
                            earning_pct,
                        )
                        blended_rekey, blended_selected, blended_boundary = avoidance_rate(
                            replace_target(target_name, attack_aum, matured, blended_rate)
                        )

                        for declared_apr_pct in DECLARED_APR_PCTS:
                            rows.append(
                                {
                                    "direction": direction,
                                    "holding_label": holding_label,
                                    "holding_seconds": holding_seconds,
                                    "horizon_label": horizon_label,
                                    "horizon_seconds": horizon_seconds,
                                    "attack_pct_of_baseline": attack_pct,
                                    "attack_aum_cdt": amount_cdt(attack_aum),
                                    "new_aum_earning_pct": earning_pct,
                                    "declared_apr_pct": declared_apr_pct,
                                    "matured_attack_aum_cdt": amount_cdt(matured),
                                    "maturation_fraction": maturation_fraction(attack_aum, matured),
                                    "baseline_avoidance_bps": rate_bps(baseline),
                                    "immediate_stale_avoidance_bps": rate_bps(immediate),
                                    "matured_stale_avoidance_bps": rate_bps(matured_stale),
                                    "blended_rekey_avoidance_bps": rate_bps(blended_rekey),
                                    "immediate_shift_bps": rate_bps(immediate - baseline),
                                    "matured_shift_bps": rate_bps(matured_stale - baseline),
                                    "blended_rekey_shift_bps": rate_bps(blended_rekey - baseline),
                                    "blended_target_rate_bps": rate_bps(blended_rate),
                                    "matured_selected_aum_cdt": amount_cdt(matured_selected),
                                    "blended_rekey_selected_aum_cdt": amount_cdt(blended_selected),
                                    "matured_boundary_rate_bps": rate_bps(matured_boundary),
                                    "blended_rekey_boundary_rate_bps": rate_bps(blended_boundary),
                                    "gross_incremental_protocol_obligation_cdt": amount_cdt(
                                        gross_incremental_obligation_atoms(
                                            attack_aum,
                                            declared_apr_pct,
                                            holding_seconds,
                                        )
                                    ),
                                }
                            )
    assert len(rows) == EXPECTED_ROWS
    return rows


def run_self_tests() -> list[str]:
    tests: list[str] = []
    baseline_atoms = cdt(BASELINE_SYSTEM_AUM_CDT)

    assert sum(v.exact_aum for v in BASELINE_VAULTS) == baseline_atoms
    baseline, selected, boundary = avoidance_rate(BASELINE_VAULTS)
    expected = (
        cdt(4_000_000) * pct_rate(1)
        + cdt(4_000_000) * pct_rate(3)
        + cdt(1_000_000) * pct_rate(8)
    ) // cdt(9_000_000)
    assert selected == cdt(9_000_000)
    assert boundary == pct_rate(8)
    assert baseline == expected
    tests.append("cheapest-9% partial boundary")

    assert band_floor(109 * BPS_RATE_WAD) == 100 * BPS_RATE_WAD
    assert band_floor(110 * BPS_RATE_WAD) == 110 * BPS_RATE_WAD
    tests.append("fixed 0.1%-band floor")

    for _, horizon in MATURATION_HORIZONS:
        assert horizon <= MAX_HORIZON_SECONDS
        for attack_pct in ATTACK_PCTS:
            amount = baseline_atoms * attack_pct // 100
            assert mature_amount(amount, 0, horizon) == 0
    tests.append("no same-tx weight")

    for _, horizon in MATURATION_HORIZONS:
        times = sorted({0, 1, *(seconds for _, seconds in HOLDING_TIMES), horizon})
        for attack_pct in ATTACK_PCTS:
            amount = baseline_atoms * attack_pct // 100
            values = [mature_amount(amount, elapsed, horizon) for elapsed in times]
            assert values == sorted(values)
            assert all(value <= amount for value in values)
            assert mature_amount(amount, horizon, horizon) == amount
            assert mature_amount(amount, MAX_HORIZON_SECONDS, horizon) == amount
    tests.extend(("discoveryAum <= exactAum", "monotonic maturation", "full by H"))

    for pending in (0, cdt(1), cdt(5)):
        for promoted in (0, cdt(2), cdt(7)):
            account = DiscoveryAccount(
                exact_aum=cdt(20) + pending + promoted,
                incumbent_discovery_aum=cdt(20),
                promoted_aum=promoted,
                pending_aum=pending,
            )
            for requested in (0, min(cdt(1), account.exact_aum), account.exact_aum):
                trial = DiscoveryAccount(**vars(account))
                removed_pending, removed_promoted, _ = trial.withdraw(requested)
                assert removed_pending == min(pending, requested)
                assert removed_promoted == min(promoted, max(requested - pending, 0))
                assert trial.discovery_aum <= trial.exact_aum
    tests.append("withdrawal removes pending first")

    assert max(horizon for _, horizon in MATURATION_HORIZONS) <= MAX_HORIZON_SECONDS
    assert max(seconds for _, seconds in HOLDING_TIMES) <= MAX_HORIZON_SECONDS
    tests.append("no horizon or holding time > 7d")
    return tests


def shift_as_int(row: dict[str, str | int], field: str) -> int:
    value = str(row[field])
    sign = -1 if value.startswith("-") else 1
    unsigned = value.removeprefix("-")
    whole, fractional = unsigned.split(".")
    return sign * (int(whole) * 10**6 + int(fractional))


def describe(row: dict[str, str | int], field: str) -> str:
    return (
        f"{row['direction']}, attack={row['attack_pct_of_baseline']}%, "
        f"hold={row['holding_label']}, H={row['horizon_label']}, "
        f"new-AUM earns={row['new_aum_earning_pct']}%, "
        f"declared={row['declared_apr_pct']}%, {field}={row[field]} bp"
    )


def write_csv(path: Path, rows: list[dict[str, str | int]]) -> str:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=CSV_FIELDS, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output",
        type=Path,
        default=Path(__file__).with_name("results") / "curator_discovery_maturation.csv",
        help="CSV output path",
    )
    parser.add_argument(
        "--self-test-only",
        action="store_true",
        help="run invariant checks without writing the scenario CSV",
    )
    args = parser.parse_args(argv)

    if not __debug__:
        print("FAIL: run without -O; invariant assertions must remain enabled", file=sys.stderr)
        return 1

    try:
        tests = run_self_tests()
        rows = generate_rows()
        print(f"self-tests: PASS ({len(tests)}/{len(tests)})")
        for test in tests:
            print(f"  PASS {test}")
        print(f"scenario rows: PASS ({len(rows)}/{EXPECTED_ROWS})")

        if not args.self_test_only:
            digest = write_csv(args.output, rows)
            print(f"csv: {args.output}")
            print(f"sha256: {digest}")

        downward = [row for row in rows if row["direction"] == "downward-low"]
        upward = [row for row in rows if row["direction"] == "upward-high"]
        worst_down = min(downward, key=lambda row: shift_as_int(row, "blended_rekey_shift_bps"))
        worst_up = max(upward, key=lambda row: shift_as_int(row, "blended_rekey_shift_bps"))
        print("worst blended-rekey downward: " + describe(worst_down, "blended_rekey_shift_bps"))
        print("worst blended-rekey upward: " + describe(worst_up, "blended_rekey_shift_bps"))
        return 0
    except (AssertionError, OSError, ValueError) as exc:
        print(f"FAIL: {exc or 'invariant assertion failed'}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
