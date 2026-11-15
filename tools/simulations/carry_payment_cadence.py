#!/usr/bin/env python3
"""Deterministic CuratorVault carry cadence and seven-day grace simulation.

The model separates (a) authenticated venue yield used for observed-rate
formation, (b) the protocol lender-yield charge, and (c) rolling user-yield
lots.  It intentionally compares earning-interval attribution with the unsafe
receipt-time annualization that makes chunked payments look sporadic.

This is an economic sensitivity model, not production contract code.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import io
from dataclasses import dataclass
from fractions import Fraction
from itertools import permutations
from pathlib import Path
from random import Random

DAY = 86_400
YEAR = 365 * DAY
BPS = 10_000
BOOTSTRAP_DAYS = 7
BUFFER_DAYS = 7
LOCK_DAYS = 14
PROTOCOL_APR_BPS = 500
SIM_DAYS = 168
STOP_DAY = 84
BOTTOM_FRACTION_BPS = 5_000  # below 50% of the true trailing rate

WINDOWS = (7, 14, 28, 35)
DECIMALS = (6, 8, 18)
DECIMAL_SELF_TESTS = (0, 1, 2, 6, 8, 12, 18, 24, 36)
COUNTEREXAMPLE_DECIMALS = (0, 6, 18)
OBSERVATION_MODES = ("earning_interval", "receipt_time")
ACCRUAL_POLICIES = ("day_zero", "zero_first_7d")
EXPOSURE_PROFILES = ("constant", "partial_close_day56")

# Every volatile series has arithmetic mean 8%. Multiple periods expose the
# smoothing-window bias that a single periodic path would otherwise hide.
RATE_PATTERNS = {
    "constant_8pct": (800,),
    "volatile_14d_mean_8pct": (
        0, 200, 400, 600, 800, 1_000, 1_200,
        1_600, 1_400, 1_200, 1_000, 800, 600, 400,
    ),
    "volatile_28d_mean_8pct": (
        0, 100, 200, 300, 400, 500, 600,
        700, 800, 900, 1_000, 1_100, 1_200, 1_300,
        1_600, 1_500, 1_400, 1_300, 1_200, 1_100, 1_000,
        900, 800, 700, 600, 500, 400, 300,
    ),
    "volatile_35d_mean_8pct": (
        0, 100, 200, 300, 400, 500, 600, 700, 800,
        900, 1_000, 1_100, 1_200, 1_300, 1_400, 1_500, 1_600,
        800,
        1_600, 1_500, 1_400, 1_300, 1_200, 1_100, 1_000, 900, 800,
        700, 600, 500, 400, 300, 200, 100, 0,
    ),
}


@dataclass(frozen=True)
class PaymentPattern:
    name: str
    fixed_days: int | None
    max_cadence_days: int
    irregular_intervals: tuple[int, ...] = ()
    missed_ordinals: tuple[int, ...] = ()


PAYMENT_PATTERNS = (
    PaymentPattern("daily", 1, 1),
    PaymentPattern("6d_operational", 6, 7),
    PaymentPattern("7d", 7, 7),
    PaymentPattern("14d", 14, 14),
    PaymentPattern("30d", 30, 30),
    PaymentPattern("irregular_catchup", None, 21, (3, 11, 5, 16, 2, 9, 21, 7)),
    PaymentPattern("7d_miss_one", 7, 7, missed_ordinals=(4,)),
    PaymentPattern("7d_miss_two", 7, 7, missed_ordinals=(4, 5)),
)

FIELDS = (
    "row_type", "scenario", "accrual_policy", "observation_mode",
    "rate_pattern", "payment_pattern", "window_days", "decimals",
    "exposure_profile", "aum_usd", "protocol_apr_bps", "mean_true_apr_bps",
    "mae_bps", "max_error_bps", "zero_days_post_bootstrap",
    "bottom_days_post_bootstrap", "chunk_overshoot_bps", "stale_decay_days",
    "buffer_nonzero_pct", "buffer_longest_zero_days", "lender_forgone_usd",
    "protocol_subsidy_usd", "venue_event_capture_usd",
    "lock_opportunity_cost_usd", "protocol_subsidy_minus_lock_usd",
    "bond_bps", "capital_apr_bps", "event_yield_bps", "gas_units",
    "gas_gwei", "eth_usd", "cadence_days", "gas_cost_usd", "call_count",
    "keeper_reward_bps", "keeper_reward_usd", "keeper_profit_usd",
    "break_even_aum_usd", "claimed_yield_usd", "gas_share_bps",
    "scheduled_seconds", "inclusion_jitter_seconds", "arrival_seconds",
    "deadline_missed", "occupation_days", "top_up_seconds",
    "economic_receipt_atoms", "economic_receipt_units", "receipt_partition_atoms",
    "allocation_policy", "share_time_weights", "aggregate_allocations_atoms",
    "split_allocations_atoms", "aggregate_unallocated_atoms",
    "split_unallocated_atoms", "aggregate_release_trace", "split_release_trace",
    "relocated_atoms", "eligibility_cutoff_seconds", "aggregate_eligible_atoms",
    "split_eligible_atoms", "aggregate_eligible_facts", "split_eligible_facts",
    "atom_delta", "note",
)


class IntegerAccrual:
    """Floor payable atoms while carrying the exact numerator remainder."""

    def __init__(self, denominator: int = YEAR * BPS) -> None:
        self.denominator = denominator
        self.remainder = 0

    def accrue(self, atoms: int, rate_bps: int, seconds: int) -> int:
        numerator = atoms * rate_bps * seconds + self.remainder
        amount, self.remainder = divmod(numerator, self.denominator)
        return amount


class OneTimeCalendarGrace:
    """One fixed grace window shared by a canonical source/vault relationship."""

    def __init__(self, started_at: int) -> None:
        self.started_at = started_at
        self.expires_at = started_at + BOOTSTRAP_DAYS * DAY
        self.last_checkpoint = started_at

    def checkpoint(self, live_exposure: int, timestamp: int) -> int:
        if timestamp < self.last_checkpoint:
            raise ValueError("checkpoint timestamp moved backwards")
        eligible_start = min(max(self.last_checkpoint, self.started_at), self.expires_at)
        eligible_end = min(max(timestamp, self.started_at), self.expires_at)
        self.last_checkpoint = timestamp
        return live_exposure * max(eligible_end - eligible_start, 0)


class PerDrawBootstrap:
    """Vulnerable comparator: every draw receives a fresh seven-day window."""

    def __init__(self) -> None:
        self.lots: list[list[int]] = []

    def draw(self, amount: int) -> None:
        self.lots.append([amount, BOOTSTRAP_DAYS * DAY])

    def retire_all(self) -> None:
        self.lots.clear()

    def free_exposure_seconds(self, seconds: int) -> int:
        total = 0
        for lot in self.lots:
            span = min(seconds, lot[1])
            total += lot[0] * span
            lot[1] -= span
        return total


def payment_days(pattern: PaymentPattern, horizon: int) -> set[int]:
    days: set[int] = set()
    if pattern.fixed_days is not None:
        ordinal = 1
        day = pattern.fixed_days - 1
        while day < horizon:
            if ordinal not in pattern.missed_ordinals:
                days.add(day)
            ordinal += 1
            day += pattern.fixed_days
        return days

    day = -1
    index = 0
    while True:
        day += pattern.irregular_intervals[index % len(pattern.irregular_intervals)]
        if day >= horizon:
            break
        days.add(day)
        index += 1
    return days


def exposure_atoms(day: int, decimals: int, profile: str) -> int:
    whole = 1_000_000 * 10**decimals
    if profile == "partial_close_day56" and day >= 56:
        return whole // 2
    return whole


def rate_bps(pattern: str, day: int, stopped: bool) -> int:
    if stopped and day >= STOP_DAY:
        return 0
    values = RATE_PATTERNS[pattern]
    return values[day % len(values)]


def trailing_rate_bps(
    amounts: list[int], exposures: list[int], end_day: int, window_days: int
) -> Fraction:
    start = max(0, end_day - window_days + 1)
    numerator = sum(amounts[start : end_day + 1]) * YEAR * BPS
    denominator = sum(exposures[start : end_day + 1]) * DAY
    return Fraction(numerator, denominator) if denominator else Fraction(0)


def observed_rate_bps(
    mode: str,
    funded_by_earning_day: list[int],
    funded_by_receipt_day: list[int],
    exposures: list[int],
    day: int,
    window_days: int,
    last_payment_day: int,
    max_cadence_days: int,
) -> Fraction:
    if mode == "receipt_time":
        return trailing_rate_bps(funded_by_receipt_day, exposures, day, window_days)

    # While an adapter is within its declared maximum cadence, use only the
    # last completed earning interval. Once overdue, zero-funded live exposure
    # enters the trailing window and the stale rate decays objectively.
    if last_payment_day < 0:
        return Fraction(0)
    endpoint = last_payment_day
    if day - last_payment_day > max_cadence_days:
        endpoint = day
    return trailing_rate_bps(funded_by_earning_day, exposures, endpoint, window_days)


def fraction_str(value: Fraction, places: int = 6) -> str:
    sign = "-" if value < 0 else ""
    value = abs(value)
    scale = 10**places
    rounded = (value.numerator * scale * 2 + value.denominator) // (2 * value.denominator)
    whole, frac = divmod(rounded, scale)
    return f"{sign}{whole}.{frac:0{places}d}"


def usd_from_atoms(atoms: int, decimals: int) -> Fraction:
    return Fraction(atoms, 10**decimals)


def native_units_str(atoms: int, decimals: int) -> str:
    """Render an integer native amount exactly at the asset's precision."""
    if decimals == 0:
        return str(atoms)
    whole, fraction = divmod(atoms, 10**decimals)
    return f"{whole}.{fraction:0{decimals}d}"


def empty_row(row_type: str, scenario: str) -> dict[str, str]:
    row = {field: "" for field in FIELDS}
    row["row_type"] = row_type
    row["scenario"] = scenario
    return row


def attribute_chunk_by_exposure_seconds(
    total: int, exposures: list[int], start_day: int, end_day: int
) -> tuple[dict[int, int], int]:
    """Sensitivity comparator using only interval exposure-seconds.

    This intentionally avoids the unknowable true yield of each day, but it
    does not settle production receipt identity, rounding, or residue ownership.
    """
    weights = {
        str(day): exposures[day] * DAY
        for day in range(start_day, end_day + 1)
        if exposures[day] > 0
    }
    allocated, remainder = allocate_by_share_seconds(total, weights)
    return {int(day): amount for day, amount in allocated.items()}, remainder


def simulate_rate_row(
    accrual_policy: str,
    observation_mode: str,
    pattern_name: str,
    payment: PaymentPattern,
    window_days: int,
    decimals: int,
    profile: str,
    stopped: bool,
) -> dict[str, str]:
    horizon = SIM_DAYS
    pay_days = payment_days(payment, horizon)
    exposures = [exposure_atoms(day, decimals, profile) for day in range(horizon)]
    generated = [0] * horizon
    lender_due = [0] * horizon
    funded_by_earning = [0] * horizon
    funded_by_receipt = [0] * horizon
    observed: list[Fraction] = []
    truth: list[Fraction] = []
    pending_lots: list[tuple[int, int]] = []
    pending_values: list[int] = []
    unpaid_generated = 0
    unpaid_due_by_day: list[list[int]] = []
    venue_accrual = IntegerAccrual()
    lender_accrual = IntegerAccrual()
    forgiven_accrual = IntegerAccrual()
    last_payment = -1
    lender_forgone = 0
    total_authenticated = 0
    unattributed_rate_dust = 0

    for day in range(horizon):
        aum = exposures[day]
        true_rate = rate_bps(pattern_name, day, stopped)
        generated[day] = venue_accrual.accrue(aum, true_rate, DAY)
        unpaid_generated += generated[day]

        charged = not (accrual_policy == "zero_first_7d" and day < BOOTSTRAP_DAYS)
        if charged:
            lender_due[day] = lender_accrual.accrue(aum, PROTOCOL_APR_BPS, DAY)
        else:
            forgone = forgiven_accrual.accrue(aum, PROTOCOL_APR_BPS, DAY)
            lender_forgone += forgone
        unpaid_due_by_day.append([day, lender_due[day]])

        if day in pay_days and unpaid_generated:
            gross = unpaid_generated
            unpaid_generated = 0
            # Allocate the authenticated chunk across its checkpointed earning
            # interval by exposure-seconds. Do not assume the adapter knows the
            # hidden true source yield of each day.
            allocation, allocation_remainder = attribute_chunk_by_exposure_seconds(
                gross, exposures, last_payment + 1, day
            )
            for source_day, amount in allocation.items():
                funded_by_earning[source_day] += amount
            unattributed_rate_dust += allocation_remainder
            total_authenticated += gross
            funded_by_receipt[day] += gross

            remaining_for_lender = gross
            lender_paid = 0
            for due_lot in unpaid_due_by_day:
                take = min(due_lot[1], remaining_for_lender)
                due_lot[1] -= take
                remaining_for_lender -= take
                lender_paid += take
                if remaining_for_lender == 0:
                    break
            user_yield = gross - lender_paid
            if user_yield:
                pending_lots.append((day + BUFFER_DAYS, user_yield))
            last_payment = day

        pending_lots = [(expiry, amount) for expiry, amount in pending_lots if expiry > day]
        pending_values.append(sum(amount for _, amount in pending_lots))

        observed.append(
            observed_rate_bps(
                observation_mode,
                funded_by_earning,
                funded_by_receipt,
                exposures,
                day,
                window_days,
                last_payment,
                payment.max_cadence_days,
            )
        )
        truth.append(trailing_rate_bps(generated, exposures, day, window_days))

    assert sum(funded_by_earning) + unattributed_rate_dust == total_authenticated

    eval_start = BOOTSTRAP_DAYS
    eval_end = STOP_DAY if stopped else horizon
    errors = [abs(observed[d] - truth[d]) for d in range(eval_start, eval_end)]
    zeros = sum(observed[d] == 0 for d in range(eval_start, eval_end))
    bottoms = sum(
        truth[d] > 0 and observed[d] * BPS < truth[d] * BOTTOM_FRACTION_BPS
        for d in range(eval_start, eval_end)
    )
    overshoots = [max(observed[d] - truth[d], Fraction(0)) for d in pay_days if d < eval_end]

    active_pending = pending_values[eval_start:eval_end]
    # Include the full post-bootstrap interval. Dropping the initial zeros would
    # hide onboarding gaps for 14d/30d venues that have not paid their first lot.
    continuity_slice = active_pending
    nonzero_pct = (
        Fraction(sum(value > 0 for value in continuity_slice) * 100, len(continuity_slice))
        if continuity_slice else Fraction(0)
    )
    longest_zero = 0
    run = 0
    for value in continuity_slice:
        run = 0 if value > 0 else run + 1
        longest_zero = max(longest_zero, run)

    stale_decay = ""
    if stopped:
        threshold = Fraction(PROTOCOL_APR_BPS, 10)
        hit = next((d for d in range(STOP_DAY, horizon) if observed[d] <= threshold), None)
        stale_decay = str(hit - STOP_DAY) if hit is not None else f">{horizon - STOP_DAY}"

    row = empty_row("rate", "yield_stops" if stopped else "active_yield")
    row.update(
        {
            "accrual_policy": accrual_policy,
            "observation_mode": observation_mode,
            "rate_pattern": pattern_name,
            "payment_pattern": payment.name,
            "window_days": str(window_days),
            "decimals": str(decimals),
            "exposure_profile": profile,
            "aum_usd": "1000000",
            "protocol_apr_bps": str(PROTOCOL_APR_BPS),
            "mean_true_apr_bps": fraction_str(Fraction(sum(RATE_PATTERNS[pattern_name]), len(RATE_PATTERNS[pattern_name]))),
            "mae_bps": fraction_str(sum(errors, Fraction(0)) / len(errors)),
            "max_error_bps": fraction_str(max(errors, default=Fraction(0))),
            "zero_days_post_bootstrap": str(zeros),
            "bottom_days_post_bootstrap": str(bottoms),
            "chunk_overshoot_bps": fraction_str(max(overshoots, default=Fraction(0))),
            "stale_decay_days": stale_decay,
            "buffer_nonzero_pct": fraction_str(nonzero_pct),
            "buffer_longest_zero_days": str(longest_zero),
            "lender_forgone_usd": fraction_str(usd_from_atoms(lender_forgone, decimals)),
            "note": "completed earning interval; overdue exposure decays" if observation_mode == "earning_interval" else "unsafe receipt-time comparator",
        }
    )
    return row


def gas_rows() -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    aum_apr = ((100_000, 200), (1_000_000, 500), (10_000_000, 800), (100_000_000, 1_000))
    for gas_units in (120_000, 250_000, 500_000):
        for gas_gwei in (1, 5, 20, 50):
            for eth_usd in (2_000, 4_000):
                for call_count in (1, 2):
                    gas_cost = Fraction(gas_units * call_count * gas_gwei * eth_usd, 10**9)
                    for cadence in (1, 6, 7, 14, 30):
                        for reward_bps in (25, 50, 100, 200):
                            for aum, apr in aum_apr:
                                claimed = Fraction(aum * apr * cadence, BPS * 365)
                                share_bps = gas_cost * BPS / claimed
                                reward = claimed * reward_bps / BPS
                                break_even = Fraction(
                                    gas_cost * BPS * BPS * 365,
                                    apr * cadence * reward_bps,
                                )
                                row = empty_row("gas", "keeper_cost")
                                row.update(
                                    {
                                        "aum_usd": str(aum), "mean_true_apr_bps": str(apr),
                                        "gas_units": str(gas_units), "gas_gwei": str(gas_gwei),
                                        "eth_usd": str(eth_usd), "cadence_days": str(cadence),
                                        "gas_cost_usd": fraction_str(gas_cost),
                                        "call_count": str(call_count),
                                        "keeper_reward_bps": str(reward_bps),
                                        "keeper_reward_usd": fraction_str(reward),
                                        "keeper_profit_usd": fraction_str(reward - gas_cost),
                                        "break_even_aum_usd": fraction_str(break_even),
                                        "claimed_yield_usd": fraction_str(claimed),
                                        "gas_share_bps": fraction_str(share_bps),
                                        "note": "gas_units is per call; two-call case models async request+claim",
                                    }
                                )
                                rows.append(row)
    return rows


def grace_savings(aum: int, free_exposure_seconds: int, apr_bps: int = PROTOCOL_APR_BPS) -> Fraction:
    return Fraction(free_exposure_seconds * apr_bps, YEAR * BPS)


def calendar_free_exposure(
    events: tuple[tuple[int, int], ...], end_timestamp: int
) -> int:
    """Integrate exposure inside one fixed grace window.

    Each event is ``(timestamp, live exposure after the event)``. The first
    event starts the relationship and therefore fixes the common expiry.
    """
    if not events or events[0][0] > end_timestamp:
        raise ValueError("grace requires an initial event before the end")
    tracker = OneTimeCalendarGrace(events[0][0])
    current = events[0][1]
    total = 0
    for timestamp, next_exposure in events[1:]:
        total += tracker.checkpoint(current, timestamp)
        current = next_exposure
    total += tracker.checkpoint(current, end_timestamp)
    return total


def lock_cost(
    aum: int, bond_bps: int, capital_apr_bps: int, occupation_days: int
) -> Fraction:
    bridge = Fraction(aum * PROTOCOL_APR_BPS * LOCK_DAYS, BPS * 365)
    locked = Fraction(aum * bond_bps, BPS) + bridge
    return locked * capital_apr_bps * occupation_days / (BPS * 365)


def attack_rows() -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    aum = 10_000_000
    dust = 1
    horizon_seconds = BOOTSTRAP_DAYS * DAY
    day6 = 6 * DAY
    initial_free = calendar_free_exposure(((0, aum),), horizon_seconds)
    day6_top_up_free = calendar_free_exposure(
        ((0, dust), (day6, aum)), horizon_seconds
    )
    attack_specs = (
        # name, calendar free, reset free, capital sets, calendar/reset active days, top-up
        ("initial_grace_only", initial_free, initial_free, 1, 7, 7, None),
        (
            "dust_then_large_day6", day6_top_up_free,
            aum * horizon_seconds, 1, 1, 7, day6,
        ),
        ("retire_redraw_4x", initial_free, aum * horizon_seconds * 4, 1, 28, 28, None),
        ("wrapper_same_template_4x", initial_free, aum * horizon_seconds * 4, 4, 7, 7, None),
        ("wrapper_new_template_4x", initial_free, aum * horizon_seconds * 4, 4, 7, 7, None),
    )
    for (
        name, calendar_free, reset_free, capital_sets,
        calendar_active_days, reset_active_days, top_up,
    ) in attack_specs:
        for policy, free_seconds, active_days in (
            ("one_time_calendar_grace", calendar_free, calendar_active_days),
            ("per_draw_or_wrapper_reset", reset_free, reset_active_days),
        ):
            # Include the settled 0.05% phi floor as the mandatory-minimum case,
            # plus materially overcollateralized sensitivities.
            for bond_bps in (5, 500, 2_000):
                for capital_apr in (500, 1_000, 2_000):
                    savings = grace_savings(aum, free_seconds)
                    occupied_per_set = active_days + LOCK_DAYS
                    total_occupation = occupied_per_set * capital_sets
                    opportunity = (
                        lock_cost(aum, bond_bps, capital_apr, occupied_per_set)
                        * capital_sets
                    )
                    row = empty_row("attack", name)
                    row.update(
                        {
                            "accrual_policy": policy, "aum_usd": str(aum),
                            "protocol_apr_bps": str(PROTOCOL_APR_BPS),
                            "lender_forgone_usd": fraction_str(savings),
                            "protocol_subsidy_usd": fraction_str(savings),
                            "lock_opportunity_cost_usd": fraction_str(opportunity),
                            "protocol_subsidy_minus_lock_usd": fraction_str(savings - opportunity),
                            "bond_bps": str(bond_bps),
                            "capital_apr_bps": str(capital_apr),
                            "occupation_days": str(total_occupation),
                            "top_up_seconds": "" if top_up is None else str(top_up),
                            "note": (
                                f"{capital_sets} capital set(s), each active {active_days}d then occupied through 14d withdrawal delay; "
                                + (
                                    "one-time policy assumes canonical inner-source identity across admitted templates"
                                    if name == "wrapper_new_template_4x" and policy == "one_time_calendar_grace"
                                    else "all draws share the relationship calendar expiry"
                                )
                            ),
                        }
                    )
                    rows.append(row)

    # Informational venue-quality scenario only. Snapshot rewards neither alter
    # the carry subsidy nor create a special lender charge in this model.
    event_row = empty_row("venue_risk", "snapshot_reward_event_information")
    event_row.update(
        {
            "aum_usd": str(aum),
            "event_yield_bps": "100",
            "venue_event_capture_usd": fraction_str(Fraction(aum * 100, BPS)),
            "note": "venue quality/product-placement risk; no carry anti-sniping charge",
        }
    )
    rows.append(event_row)
    return rows


def boundary_rows() -> list[dict[str, str]]:
    rows = []
    aum = 1_000_000
    for offset, label in ((-1, "7d_minus_1s"), (0, "7d_exact"), (1, "7d_plus_1s")):
        elapsed = BOOTSTRAP_DAYS * DAY + offset
        free = min(elapsed, BOOTSTRAP_DAYS * DAY)
        charged = max(elapsed - free, 0)
        row = empty_row("boundary", label)
        row.update(
            {
                "accrual_policy": "one_time_calendar_grace",
                "aum_usd": str(aum), "protocol_apr_bps": str(PROTOCOL_APR_BPS),
                "lender_forgone_usd": fraction_str(grace_savings(aum, aum * free)),
                "note": f"charged_exposure_seconds={aum * charged}; observation matures at >=7d",
            }
        )
        rows.append(row)
    return rows


def cadence_jitter_rows() -> list[dict[str, str]]:
    """Timestamp-level operational target versus the exact hard deadline."""
    deadline = 7 * DAY
    cases = (
        ("6d_no_jitter", 6 * DAY, 0),
        ("6d_plus_12h", 6 * DAY, DAY // 2),
        ("6d_plus_1d", 6 * DAY, DAY),
        ("6d_plus_1d_plus_1s", 6 * DAY, DAY + 1),
        ("7d_no_jitter", 7 * DAY, 0),
        ("7d_plus_1s", 7 * DAY, 1),
        ("7d_plus_1h", 7 * DAY, 3_600),
    )
    rows: list[dict[str, str]] = []
    for name, scheduled, jitter in cases:
        arrival = scheduled + jitter
        missed = arrival > deadline
        row = empty_row("cadence_boundary", name)
        row.update(
            {
                "payment_pattern": "6d_operational" if scheduled == 6 * DAY else "7d_exact",
                "scheduled_seconds": str(scheduled),
                "inclusion_jitter_seconds": str(jitter),
                "arrival_seconds": str(arrival),
                "deadline_missed": str(missed).lower(),
                "note": f"7d hard deadline; remaining_slack_seconds={deadline - arrival}",
            }
        )
        rows.append(row)
    return rows


def build_rows() -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    for stopped in (False, True):
        for accrual_policy in ACCRUAL_POLICIES:
            for observation_mode in OBSERVATION_MODES:
                for pattern_name in RATE_PATTERNS:
                    for payment in PAYMENT_PATTERNS:
                        for window_days in WINDOWS:
                            for decimals in DECIMALS:
                                for profile in EXPOSURE_PROFILES:
                                    rows.append(
                                        simulate_rate_row(
                                            accrual_policy, observation_mode, pattern_name, payment,
                                            window_days, decimals, profile, stopped,
                                        )
                                    )
    rows.extend(gas_rows())
    rows.extend(attack_rows())
    rows.extend(boundary_rows())
    rows.extend(cadence_jitter_rows())
    rows.extend(counterexample_rows())
    return rows


def csv_bytes(rows: list[dict[str, str]]) -> bytes:
    stream = io.StringIO(newline="")
    writer = csv.DictWriter(stream, fieldnames=FIELDS, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return stream.getvalue().encode("utf-8")


def allocate_by_share_seconds(
    total: int, share_seconds: dict[str, int]
) -> tuple[dict[str, int], int]:
    """Floor each weighted amount and return the unallocated remainder."""
    denominator = sum(share_seconds.values())
    if denominator <= 0:
        raise ValueError("positive share-time required")
    allocations = {
        name: total * seconds // denominator
        for name, seconds in sorted(share_seconds.items())
    }
    remainder = total - sum(allocations.values())
    return allocations, remainder


class TelescopingPrefixComparator:
    """Naive cumulative-prefix comparator for one frozen weight set.

    Telescoping restores final amount additivity for one fixed set of weights,
    but it does not preserve which recognition lot releases each native atom.
    It is a counterexample mechanism, not a production allocation choice.
    """

    def __init__(self) -> None:
        self._states: dict[str, dict[str, object]] = {}

    def distribute(
        self, cohort: str, amount: int, share_seconds: dict[str, int]
    ) -> tuple[dict[str, int], int]:
        weights = tuple(sorted(share_seconds.items()))
        if any(seconds < 0 for _, seconds in weights) or sum(x[1] for x in weights) <= 0:
            raise ValueError("positive share-time required")
        state = self._states.get(cohort)
        if state is None:
            state = {
                "weights": weights,
                "received": 0,
                "paid": {name: 0 for name, _ in weights},
            }
            self._states[cohort] = state
        elif state["weights"] != weights:
            raise ValueError("share-time change requires a new cohort")

        state["received"] = int(state["received"]) + amount
        received = int(state["received"])
        denominator = sum(seconds for _, seconds in weights)
        paid = state["paid"]
        assert isinstance(paid, dict)
        incremental: dict[str, int] = {}
        for name, seconds in weights:
            entitlement = received * seconds // denominator
            prior = int(paid[name])
            incremental[name] = entitlement - prior
            paid[name] = entitlement
        held = received - sum(int(value) for value in paid.values())
        assert sum(int(value) for value in paid.values()) + held == received
        return incremental, held

    def remainder(self, cohort: str) -> int:
        state = self._states[cohort]
        paid = state["paid"]
        assert isinstance(paid, dict)
        return int(state["received"]) - sum(int(value) for value in paid.values())


def allocation_str(allocation: dict[str, int]) -> str:
    return ";".join(f"{name}={allocation[name]}" for name in sorted(allocation))


def trace_str(trace: list[dict[str, int]]) -> str:
    return "|".join(f"r{index}:{allocation_str(allocation)}" for index, allocation in enumerate(trace))


def trace_relocated_atoms(
    aggregate_trace: list[dict[str, int]], split_trace: list[dict[str, int]]
) -> int:
    """Count atoms placed in different receipt lots, ignoring final owner totals."""
    if len(aggregate_trace) != len(split_trace):
        raise ValueError("aligned receipt slots required")
    distance = 0
    for aggregate, split in zip(aggregate_trace, split_trace):
        owners = set(aggregate) | set(split)
        distance += sum(abs(aggregate.get(owner, 0) - split.get(owner, 0)) for owner in owners)
    if distance % 2:
        raise AssertionError("allocation trace does not conserve the same final amount")
    return distance // 2


def eligible_recognition_facts(
    receipts: tuple[tuple[str, int, int], ...], cutoff: int
) -> tuple[tuple[str, ...], int]:
    """Return lots still inside their seven-day recognition-time eligibility."""
    eligible_receipts = tuple(
        receipt
        for receipt in receipts
        if receipt[1] + BUFFER_DAYS * DAY > cutoff
    )
    return (
        tuple(receipt_id for receipt_id, _, _ in eligible_receipts),
        sum(atoms for _, _, atoms in eligible_receipts),
    )


def counterexample_rows() -> list[dict[str, str]]:
    """Policy-neutral rounding and recognition counterexample vectors."""
    rows: list[dict[str, str]] = []
    weights = {"alice": 1, "bob": 2}
    parts = (1, 1, 1)
    total = sum(parts)

    aggregate_allocations, aggregate_remainder = allocate_by_share_seconds(total, weights)
    split_allocations = {name: 0 for name in weights}
    split_remainder = 0
    for part in parts:
        allocation, remainder = allocate_by_share_seconds(part, weights)
        split_remainder += remainder
        for name, atoms in allocation.items():
            split_allocations[name] += atoms

    split_prefix = TelescopingPrefixComparator()
    split_trace: list[dict[str, int]] = []
    for part in parts:
        allocation, _ = split_prefix.distribute("economic-receipt", part, weights)
        split_trace.append(allocation)
    aggregate_prefix = TelescopingPrefixComparator()
    aggregate_final, _ = aggregate_prefix.distribute("economic-receipt", total, weights)
    zero = {name: 0 for name in weights}
    aggregate_trace = [dict(zero), dict(zero), aggregate_final]
    relocated = trace_relocated_atoms(aggregate_trace, split_trace)

    cutoff = 8 * DAY
    aggregate_receipts = (("economic-receipt@6d", 6 * DAY, total),)
    split_receipts = (
        ("economic-receipt-part-1@0d", 0, 1),
        ("economic-receipt-part-2@6d", 6 * DAY, 2),
    )
    aggregate_facts, aggregate_eligible = eligible_recognition_facts(aggregate_receipts, cutoff)
    split_facts, split_eligible = eligible_recognition_facts(split_receipts, cutoff)

    for decimals in COUNTEREXAMPLE_DECIMALS:
        common = {
            "decimals": str(decimals),
            "economic_receipt_atoms": str(total),
            "economic_receipt_units": native_units_str(total, decimals),
            "share_time_weights": allocation_str(weights),
        }

        floor_row = empty_row("counterexample", "per_window_floor_split_vs_aggregate")
        floor_row.update(common)
        floor_row.update(
            {
                "receipt_partition_atoms": "1+1+1",
                "allocation_policy": "independent_per_window_floor_comparator",
                "aggregate_allocations_atoms": allocation_str(aggregate_allocations),
                "split_allocations_atoms": allocation_str(split_allocations),
                "aggregate_unallocated_atoms": str(aggregate_remainder),
                "split_unallocated_atoms": str(split_remainder),
                "atom_delta": str(sum(split_allocations.values()) - sum(aggregate_allocations.values())),
                "note": "same three-atom economic receipt; partition alone changes allocated native atoms",
            }
        )
        rows.append(floor_row)

        prefix_row = empty_row("counterexample", "telescoping_prefix_changes_atom_placement")
        prefix_row.update(common)
        prefix_row.update(
            {
                "receipt_partition_atoms": "1+1+1",
                "allocation_policy": "naive_telescoping_prefix_comparator",
                "aggregate_allocations_atoms": allocation_str(aggregate_allocations),
                "split_allocations_atoms": allocation_str(
                    {
                        name: sum(step[name] for step in split_trace)
                        for name in weights
                    }
                ),
                "aggregate_unallocated_atoms": str(aggregate_remainder),
                "split_unallocated_atoms": str(split_prefix.remainder("economic-receipt")),
                "aggregate_release_trace": trace_str(aggregate_trace),
                "split_release_trace": trace_str(split_trace),
                "relocated_atoms": str(relocated),
                "atom_delta": "0",
                "note": "final owner totals match, but one atom is released in a different recognition lot",
            }
        )
        rows.append(prefix_row)

        recognition_row = empty_row("counterexample", "recognition_time_changes_eligible_facts")
        recognition_row.update(common)
        recognition_row.update(
            {
                "receipt_partition_atoms": "aggregate=3@6d;split=1@0d+2@6d",
                "allocation_policy": "recognized_at_plus_7d_eligibility_comparator",
                "eligibility_cutoff_seconds": str(cutoff),
                "aggregate_eligible_atoms": str(aggregate_eligible),
                "split_eligible_atoms": str(split_eligible),
                "aggregate_eligible_facts": ";".join(aggregate_facts),
                "split_eligible_facts": ";".join(split_facts),
                "atom_delta": str(split_eligible - aggregate_eligible),
                "note": "at day 8 the day-0 split lot has matured; recognition timing changes the eligible fact set",
            }
        )
        rows.append(recognition_row)

    return rows


def run_self_tests() -> int:
    tests = 0
    if not __debug__:
        raise RuntimeError("self-tests require assertions; do not use python -O")

    rng = Random(0xCA11D3)
    for decimals in DECIMAL_SELF_TESTS:
        for _ in range(500):
            atoms = rng.randrange(1, 10_000_000 * 10**decimals)
            rate = rng.randrange(0, 2_001)
            spans = [rng.randrange(1, 5 * DAY) for _ in range(rng.randrange(1, 30))]
            acc = IntegerAccrual()
            partitioned = sum(acc.accrue(atoms, rate, span) for span in spans)
            aggregate, remainder = divmod(atoms * rate * sum(spans), YEAR * BPS)
            assert partitioned == aggregate
            assert acc.remainder == remainder
    tests += 1

    assert all(sum(values) == 800 * len(values) for values in RATE_PATTERNS.values())
    volatile = [values for name, values in RATE_PATTERNS.items() if name != "constant_8pct"]
    assert {min(values) for values in volatile} == {0}
    assert {max(values) for values in volatile} == {1_600}
    tests += 1

    # A late depositor receives only its post-deposit share-time.
    ownership, ownership_remainder = allocate_by_share_seconds(
        8_000_000, {"early": 700, "late": 100}
    )
    assert ownership == {"early": 7_000_000, "late": 1_000_000}
    assert ownership_remainder == 0
    # The indivisible comparator remainder remains unallocated rather than
    # being donated repeatedly to whichever owner sorts last.
    dust_ownership, dust_remainder = allocate_by_share_seconds(
        1, {"alice": 1, "bob": 1}
    )
    assert dust_ownership == {"alice": 0, "bob": 0}
    assert dust_remainder == 1
    tests += 1

    # The telescoping-prefix comparator restores final totals for one frozen
    # weight set without assigning dust to the last iteration key. This does
    # not establish a production policy: the release-lot counterexample below
    # shows that final-total equality is weaker than recognition-time equality.
    allocator = TelescopingPrefixComparator()
    first, remainder = allocator.distribute("same", 1, {"alice": 1, "bob": 1})
    second, remainder2 = allocator.distribute("same", 1, {"bob": 1, "alice": 1})
    assert first == {"alice": 0, "bob": 0} and remainder == 1
    assert second == {"alice": 1, "bob": 1} and remainder2 == 0

    expected = None
    base_weights = {"alice": 1, "bob": 2, "carol": 3}
    for index, order in enumerate(permutations(base_weights)):
        ordered = {name: base_weights[name] for name in order}
        probe = TelescopingPrefixComparator()
        result = probe.distribute(f"perm-{index}", 11, ordered)
        if expected is None:
            expected = result
        assert result == expected

    split = TelescopingPrefixComparator()
    split_paid = {"alice": 0, "bob": 0, "carol": 0}
    split_release_trace = []
    for amount in (1, 2, 3):
        payout, _ = split.distribute("fixed", amount, base_weights)
        split_release_trace.append(payout)
        for name, value in payout.items():
            split_paid[name] += value
    aggregate = TelescopingPrefixComparator()
    aggregate_paid, aggregate_remainder = aggregate.distribute("fixed", 6, base_weights)
    assert split_paid == aggregate_paid == {"alice": 1, "bob": 2, "carol": 3}
    assert split.remainder("fixed") == aggregate_remainder == 0

    # Even with frozen weights and equal final totals, an equivalent split
    # receipt releases native atoms in different recognition lots. Here the
    # aggregate comparator releases all six atoms at r2, while the split trace
    # releases two atoms before r2.
    aggregate_release_trace = [
        {"alice": 0, "bob": 0, "carol": 0},
        {"alice": 0, "bob": 0, "carol": 0},
        aggregate_paid,
    ]
    assert split_release_trace != aggregate_release_trace
    assert trace_relocated_atoms(aggregate_release_trace, split_release_trace) == 2
    tests += 1

    # A join/leave or share change cannot reuse the frozen-weight prefix. The
    # old comparator remainder stays isolated from a late user's fact set.
    changing = TelescopingPrefixComparator()
    _, old_remainder = changing.distribute("old", 1, {"early": 1, "stayer": 1})
    new_paid, new_remainder = changing.distribute("new", 2, {"stayer": 1, "late": 1})
    assert old_remainder == 1 and new_paid == {"late": 1, "stayer": 1} and new_remainder == 0
    assert changing.remainder("old") == 1
    try:
        changing.distribute("old", 1, {"early": 1, "stayer": 2})
        raise AssertionError("weight change must require a new cohort")
    except ValueError:
        pass
    tests += 1

    # Independent floors are not partition-additive. The exact three-atom
    # vector holds at 0, 6, and 18 asset decimals because all math is native.
    for decimals in COUNTEREXAMPLE_DECIMALS:
        assert native_units_str(3, decimals) == (
            "3" if decimals == 0 else "0." + "0" * (decimals - 1) + "3"
        )
        aggregated, aggregate_dust = allocate_by_share_seconds(3, {"alice": 1, "bob": 2})
        split_totals = {"alice": 0, "bob": 0}
        split_dust = 0
        for part in (1, 1, 1):
            allocation, dust = allocate_by_share_seconds(part, {"alice": 1, "bob": 2})
            split_dust += dust
            for name, amount in allocation.items():
                split_totals[name] += amount
        assert aggregated == {"alice": 1, "bob": 2} and aggregate_dust == 0
        assert split_totals == {"alice": 0, "bob": 0} and split_dust == 3
    tests += 1

    # Recognition timestamps are economic facts. At day eight, a one-atom
    # part recognized on day zero has matured out of a seven-day eligible set;
    # aggregating all three atoms at day six leaves all three eligible.
    cutoff = 8 * DAY
    aggregate_facts, aggregate_eligible = eligible_recognition_facts(
        (("economic-receipt@6d", 6 * DAY, 3),), cutoff
    )
    split_facts, split_eligible = eligible_recognition_facts(
        (
            ("economic-receipt-part-1@0d", 0, 1),
            ("economic-receipt-part-2@6d", 6 * DAY, 2),
        ),
        cutoff,
    )
    assert aggregate_facts == ("economic-receipt@6d",) and aggregate_eligible == 3
    assert split_facts == ("economic-receipt-part-2@6d",) and split_eligible == 2
    vectors = counterexample_rows()
    assert len(vectors) == 3 * len(COUNTEREXAMPLE_DECIMALS)
    assert {int(row["decimals"]) for row in vectors} == set(COUNTEREXAMPLE_DECIMALS)
    tests += 1

    allocation, source_dust = attribute_chunk_by_exposure_seconds(400, [100, 300], 0, 1)
    assert allocation == {0: 100, 1: 300} and source_dust == 0
    tests += 1

    # One relationship has one immutable calendar expiry. All live exposure is
    # free before it, so a day-six top-up receives exactly one free day. Exit,
    # inactivity, redraw, wrapper alias, and successor do not extend the clock.
    grace = OneTimeCalendarGrace(0)
    used = grace.checkpoint(1, 6 * DAY)
    top_up_free = grace.checkpoint(10_000, 7 * DAY)
    assert used == 1 * 6 * DAY
    assert top_up_free == 10_000 * DAY
    assert grace.expires_at == 7 * DAY
    assert grace.checkpoint(0, 14 * DAY) == 0
    relationship_alias = grace
    assert relationship_alias.expires_at == 7 * DAY
    assert relationship_alias.checkpoint(10_000, 21 * DAY) == 0

    paused = OneTimeCalendarGrace(0)
    before_exit = paused.checkpoint(1_000_000, 3 * DAY)
    during_exit = paused.checkpoint(0, 10 * DAY)
    after_redraw = paused.checkpoint(1_000_000, 20 * DAY)
    assert before_exit == 1_000_000 * 3 * DAY
    assert during_exit == after_redraw == 0
    tests += 1

    # Exact bad case: retiring/redrawing every seven days makes the vulnerable
    # per-draw policy charge zero for a continuous 28-day position.
    reset = PerDrawBootstrap()
    free = 0
    for _ in range(4):
        reset.draw(1_000_000)
        free += reset.free_exposure_seconds(BOOTSTRAP_DAYS * DAY)
        reset.retire_all()
    assert free == 1_000_000 * 28 * DAY
    one_time = OneTimeCalendarGrace(0)
    safe_free = one_time.checkpoint(1_000_000, 7 * DAY)
    for timestamp in (14 * DAY, 21 * DAY, 28 * DAY):
        safe_free += one_time.checkpoint(1_000_000, timestamp)
    assert safe_free == 1_000_000 * 7 * DAY
    tests += 1

    # Receipt-time annualization spikes; interval attribution does not for a
    # constant-rate seven-day chunk at its completion boundary.
    fortnight_pattern = next(p for p in PAYMENT_PATTERNS if p.name == "14d")
    row_interval = simulate_rate_row("day_zero", "earning_interval", "constant_8pct", fortnight_pattern, 7, 18, "constant", False)
    row_receipt = simulate_rate_row("day_zero", "receipt_time", "constant_8pct", fortnight_pattern, 7, 18, "constant", False)
    assert Fraction(row_interval["chunk_overshoot_bps"]) <= 1
    assert Fraction(row_receipt["chunk_overshoot_bps"]) > 700
    tests += 1

    # Seven-day recognized lots roll without a global cliff when a new lot is
    # recognized at every expiry boundary; fourteen-day chunks create gaps.
    weekly_pattern = next(p for p in PAYMENT_PATTERNS if p.name == "7d")
    weekly = simulate_rate_row("zero_first_7d", "earning_interval", "constant_8pct", weekly_pattern, 28, 18, "constant", False)
    fortnight = simulate_rate_row("zero_first_7d", "earning_interval", "constant_8pct", fortnight_pattern, 28, 18, "constant", False)
    assert weekly["buffer_longest_zero_days"] == "0"
    assert int(fortnight["buffer_longest_zero_days"]) >= 7
    tests += 1

    # Boundary semantics are exact.
    boundaries = boundary_rows()
    assert "charged_exposure_seconds=0" in boundaries[0]["note"]
    assert "charged_exposure_seconds=0" in boundaries[1]["note"]
    assert "charged_exposure_seconds=1000000" in boundaries[2]["note"]
    tests += 1

    jitter = {row["scenario"]: row for row in cadence_jitter_rows()}
    assert jitter["6d_plus_1d"]["deadline_missed"] == "false"
    assert jitter["6d_plus_1d_plus_1s"]["deadline_missed"] == "true"
    assert jitter["7d_no_jitter"]["deadline_missed"] == "false"
    assert jitter["7d_plus_1s"]["deadline_missed"] == "true"
    boundary_funding = [100] + [0] * 8
    boundary_exposure = [1] * 9
    at_deadline = observed_rate_bps(
        "earning_interval", boundary_funding, boundary_funding, boundary_exposure,
        7, 7, 0, 7,
    )
    after_deadline = observed_rate_bps(
        "earning_interval", boundary_funding, boundary_funding, boundary_exposure,
        8, 7, 0, 7,
    )
    assert at_deadline > 0 and after_deadline == 0
    tests += 1

    # Full output is byte-deterministic.
    first = csv_bytes(build_rows())
    second = csv_bytes(build_rows())
    assert first == second
    tests += 1
    return tests


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output", type=Path,
        default=Path("tools/simulations/results/carry_payment_cadence.csv"),
    )
    parser.add_argument("--self-test-only", action="store_true")
    args = parser.parse_args()

    passed = run_self_tests()
    print(f"self-tests: {passed}/{passed} passed")
    if args.self_test_only:
        return

    rows = build_rows()
    payload = csv_bytes(rows)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    rate_rows = sum(row["row_type"] == "rate" for row in rows)
    print(f"rows: {len(rows)} total ({rate_rows} rate scenarios)")
    print(f"output: {args.output}")
    print(f"sha256: {hashlib.sha256(payload).hexdigest()}")


if __name__ == "__main__":
    main()
