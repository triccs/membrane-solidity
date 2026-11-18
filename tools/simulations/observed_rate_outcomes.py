#!/usr/bin/env python3
"""Deterministic downstream-outcome replay for observed funded-rate windows.

The replay compares 14-, 28-, and 35-day observed-rate windows against one
common ex-post truth oracle at a time.  It also compares uncapped authenticated
rate with the obligation-capped economic rate at the owner-selected 14-day
window.  It uses only integer token accounting and Fraction ratios.  This is a
sensitivity model, not production code or a safety proof.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import io
from dataclasses import dataclass, field
from fractions import Fraction
from pathlib import Path
from random import Random

STEP_SECONDS = 12 * 60 * 60
STEPS_PER_DAY = 2
DAY = 86_400
YEAR = 365 * DAY
BPS = 10_000
WAD = 10**18
WAD_PER_BPS = 10**14
CLAIM_STEPS = 6 * STEPS_PER_DAY
STALE_STEPS = 7 * STEPS_PER_DAY
GRACE_STEPS = 7 * STEPS_PER_DAY
WARMUP_STEPS = 42 * STEPS_PER_DAY
HORIZON_STEPS = 196 * STEPS_PER_DAY
BAND_BPS = 10  # 0.1 percentage point
METRIC_SCALE = 1_000_000  # deterministic micro-basis-point metric precision
DISCOVERY_BPS = 900
MIN_AVOIDANCE_USD = 5
MAX_WALK = 32
PLACEMENT_DEPTH_BPS = tuple(range(1_000, 10_000, 1_000))

WINDOW_DAYS = (14, 28, 35)
ORACLE_DAYS = (1, 7, 14)
# Production replay uses the six-decimal served asset. Wider native-decimal
# behavior is checked independently in run_self_tests so it does not triple the
# economic scenario grid with numerically duplicate rows.
DECIMALS = (6,)
DECIMAL_SELF_TESTS = (0, 1, 2, 6, 8, 12, 18, 24, 36)
PHI_MODES = ("auto_12h", "sticky")
SHOCK_OFFSETS = (0, 1, 3, 6, 9, 11)
BASE_SHOCK_STEP = 84 * STEPS_PER_DAY

# Pre-registered decision rule. A window is selected only if it weakly beats
# every other window on all equal-scenario primary outcomes and strictly beats
# each rival on at least one. Otherwise the output is a Pareto frontier.
PRIMARY_METRICS = (
    "misallocated_usd",
    "excess_unserved_usd",
    "absolute_rate_error_bps",
    "incorrect_rank_days",
    "avoidance_threshold_error_days",
    "drop_latency_days",
    "recovery_latency_days",
)

FIELDS = (
    "row_type", "scenario", "shock_offset_hours", "window_days", "phi_mode",
    "oracle_days", "decimals", "scored_days", "demand_usd",
    "misallocated_usd", "misallocation_pct_demand", "unserved_usd",
    "reference_unserved_usd", "excess_unserved_usd",
    "fixed_path_misallocated_usd", "fixed_path_absolute_rate_error_bps",
    "fixed_path_incorrect_rank_days",
    "signed_rate_error_bps", "absolute_rate_error_bps",
    "worst_absolute_rate_error_bps", "incorrect_rank_days",
    "rank_inversion_pair_days", "avoidance_threshold_error_days",
    "signed_avoidance_error_bps", "absolute_avoidance_error_bps",
    "drop_latency_days", "recovery_latency_days", "drop_missed",
    "recovery_missed", "service_call_events", "reference_service_call_events",
    "extra_service_call_events", "phi_events", "reference_phi_events",
    "extra_phi_events", "child_failure_events", "reference_child_failure_events",
    "source_held_remainder_atoms", "reference_source_held_remainder_atoms",
    "policy_cap_source", "cap_binding_exposure_pct", "cap_binding_vault_days",
    "raw_vs_capped_rank_days", "raw_vs_capped_rank_inversion_pair_days",
    "raw_vs_capped_avoidance_days", "raw_vs_capped_placement_usd",
    "raw_vs_capped_placement_events", "mean_raw_bridge_floor_usd",
    "mean_depth_curve_placement_usd", "max_depth_curve_placement_usd",
    "placement_counterexample_step", "placement_counterexample_depth_pct",
    "placement_counterexample_raw_order", "placement_counterexample_capped_order",
    "mean_capped_bridge_floor_usd", "mean_bridge_floor_delta_usd",
    "max_bridge_floor_delta_usd", "counterexample_step",
    "counterexample_vault", "counterexample_raw_rate_bps",
    "counterexample_obligation_cap_bps", "counterexample_capped_rate_bps",
    "counterexample_raw_rank_band_bps", "counterexample_capped_rank_band_bps",
    "counterexample_raw_bridge_floor_usd", "counterexample_capped_bridge_floor_usd",
    "selection", "weight_metric", "genuine_14", "genuine_35",
    "noisy_14", "noisy_35", "noise_weight_threshold_pct", "note",
)


@dataclass(frozen=True)
class VenueSpec:
    key: str
    vault: str
    exposure_bps: int
    base_rate_bps: int
    claim_phase: int
    liquidity_bps: int
    season_phase: int


@dataclass(frozen=True)
class VaultSpec:
    name: str
    address_order: int
    initial_exposure_usd: int
    declared_rate_bps: int
    venues: tuple[VenueSpec, ...]


@dataclass(frozen=True)
class ScenarioSpec:
    name: str
    duration_steps: int
    affected_vaults: tuple[str, ...]
    note: str


VAULTS = (
    VaultSpec("alpha", 1, 24_000_000, 650, (
        VenueSpec("alpha-0", "alpha", 6_000, 800, 0, 180, 0),
        VenueSpec("alpha-1", "alpha", 4_000, 700, 3, 140, 3),
    )),
    VaultSpec("beta", 2, 22_000_000, 500, (
        VenueSpec("beta-0", "beta", 5_000, 620, 1, 130, 1),
        VenueSpec("beta-1", "beta", 5_000, 560, 6, 110, 5),
    )),
    VaultSpec("gamma", 3, 20_000_000, 800, (
        VenueSpec("gamma-0", "gamma", 7_000, 980, 2, 170, 2),
        VenueSpec("gamma-1", "gamma", 3_000, 860, 8, 120, 7),
    )),
    VaultSpec("delta", 4, 18_000_000, 300, (
        VenueSpec("delta-0", "delta", 4_000, 430, 4, 100, 4),
        VenueSpec("delta-1", "delta", 6_000, 390, 10, 90, 9),
    )),
    VaultSpec("epsilon", 5, 16_000_000, 600, (
        VenueSpec("epsilon-0", "epsilon", 5_000, 740, 5, 150, 6),
        VenueSpec("epsilon-1", "epsilon", 5_000, 680, 11, 120, 11),
    )),
)

SCENARIOS = (
    ScenarioSpec("abrupt_drop_recovery", 28 * STEPS_PER_DAY, ("beta",),
                 "beta falls to 0.4% for 28d, then recovers"),
    ScenarioSpec("temporary_dip", 5 * STEPS_PER_DAY, ("gamma",),
                 "gamma falls to 1.2% for 5d; liquidity stays healthy"),
    ScenarioSpec("missed_chunk_recovery", 18 * STEPS_PER_DAY, ("alpha",),
                 "alpha falls to 1.8%; alpha-0 misses two 6d claims"),
    ScenarioSpec("correlated_failure", 21 * STEPS_PER_DAY, ("beta", "delta"),
                 "beta and delta yield fail together; beta-0/delta-1 also fail redemption"),
)

VAULT_BY_NAME = {vault.name: vault for vault in VAULTS}
VENUE_SPECS = tuple(venue for vault in VAULTS for venue in vault.venues)
SEASONAL_BPS = (-40, -30, -20, -10, 0, 10, 20, 30, 40, 30, 20, 10, 0, -10, -20, -30)
_CACHED_ROWS: list[dict[str, str]] | None = None


class IntegerAccrual:
    """Floor native atoms and carry the exact numerator remainder."""

    def __init__(self, denominator: int = YEAR * BPS) -> None:
        self.denominator = denominator
        self.remainder = 0

    def accrue(self, atoms: int, rate_bps: int, seconds: int) -> int:
        numerator = atoms * rate_bps * seconds + self.remainder
        amount, self.remainder = divmod(numerator, self.denominator)
        return amount


class OneTimeCalendarGrace:
    """One fixed seven-day window for a canonical source/vault relationship."""

    def __init__(self, started_at_step: int) -> None:
        self.expires_at_step = started_at_step + GRACE_STEPS
        self.last_step = started_at_step

    def free_exposure_steps(self, exposure: int, step: int) -> int:
        if step < self.last_step:
            raise ValueError("grace checkpoint moved backwards")
        start = min(self.last_step, self.expires_at_step)
        end = min(step, self.expires_at_step)
        self.last_step = step
        return exposure * max(end - start, 0)


@dataclass
class VenueState:
    spec: VenueSpec
    exposure: int
    accrual: IntegerAccrual = field(default_factory=IntegerAccrual)
    unpaid: int = 0
    unpaid_start: int = 0
    last_positive_claim: int = -1
    exposure_history: list[int] = field(default_factory=list)
    generated_history: list[int] = field(default_factory=list)
    funded_history: list[int] = field(default_factory=list)
    obligation_rate_exposure_history: list[int] = field(default_factory=list)
    source_held_remainder: int = 0


@dataclass
class RouteResult:
    allocation: dict[str, int]
    unserved: int
    service_calls: int
    phi_events: int
    child_failures: int


class RedemptionBucketIndex:
    """Insertion-ordered bucket arrays with Registry-style swap-pop removal."""

    def __init__(self) -> None:
        self.members: dict[int, list[str]] = {}
        self.member_band: dict[str, int] = {}
        self.exposures: dict[str, int] = {}

    def sync(self, name: str, rate: Fraction, exposure: int) -> None:
        old_band = self.member_band.get(name)
        new_band = band_rate(rate) if exposure > 0 else None
        if old_band is not None and old_band != new_band:
            members = self.members[old_band]
            position = members.index(name)
            last = members.pop()
            if position < len(members):
                members[position] = last
            if not members:
                del self.members[old_band]
            del self.member_band[name]
        if new_band is not None and name not in self.member_band:
            self.members.setdefault(new_band, []).append(name)
            self.member_band[name] = new_band
        self.exposures[name] = exposure

    def sync_all(self, rates: dict[str, Fraction], exposures: dict[str, int]) -> None:
        # Registry mutations arrive one vault at a time. Fixed vault order makes
        # the synthetic checkpoint schedule reproducible while preserving the
        # arrays' insertion/swap-pop history between calls.
        for vault in VAULTS:
            self.sync(vault.name, rates[vault.name], exposures[vault.name])

    def next_bucket(self, start: int) -> int | None:
        candidates = [band for band, members in self.members.items() if members and band >= start]
        return min(candidates) if candidates else None

    def member_at(self, band: int, index: int) -> str | None:
        members = self.members.get(band, [])
        return members[index] if index < len(members) else None

    def bucket_aum(self, band: int) -> int:
        return sum(self.exposures[name] for name in self.members.get(band, []))

    def is_at(self, name: str, band: int, index: int) -> bool:
        return self.member_at(band, index) == name


class PersistentOuterCursor:
    """Persistent Registry bucket/index cursor with production no-wrap calls."""

    def __init__(self) -> None:
        self.band = 0
        self.index = 0

    def next_member(
        self, bucket_index: RedemptionBucketIndex,
    ) -> tuple[int, int, str] | None:
        while True:
            selected = bucket_index.next_bucket(self.band)
            if selected is None:
                self.band = 0
                self.index = 0
                return None
            if selected != self.band:
                self.band = selected
                self.index = 0
            member = bucket_index.member_at(selected, self.index)
            if member is not None:
                return selected, self.index, member
            higher = bucket_index.next_bucket(selected + 1)
            if higher is None:
                self.band = 0
                self.index = 0
                return None
            self.band = higher
            self.index = 0

    def advance(self, band: int, index: int, still_member: bool) -> None:
        self.band = band
        self.index = index + 1 if still_member else index


def fraction_str(value: Fraction, places: int = 6) -> str:
    sign = "-" if value < 0 else ""
    value = abs(value)
    scale = 10**places
    rounded = (value.numerator * scale * 2 + value.denominator) // (2 * value.denominator)
    whole, fractional = divmod(rounded, scale)
    return f"{sign}{whole}.{fractional:0{places}d}"


def empty_row(row_type: str, scenario: str = "") -> dict[str, str]:
    row = {field: "" for field in FIELDS}
    row["row_type"] = row_type
    row["scenario"] = scenario
    return row


def attribute_chunk_by_exposure(
    total: int, exposures: list[int], start: int, end: int
) -> tuple[dict[int, int], int]:
    weights = {step: exposures[step] * STEP_SECONDS for step in range(start, end + 1) if exposures[step] > 0}
    denominator = sum(weights.values())
    if denominator == 0:
        return {}, total
    allocated = {step: total * weight // denominator for step, weight in weights.items()}
    return allocated, total - sum(allocated.values())


def trailing_rate(
    amounts: list[int], exposures: list[int], end: int, steps: int
) -> Fraction:
    if end < 0:
        return Fraction(0)
    start = max(0, end - steps + 1)
    denominator = sum(exposures[start : end + 1]) * STEP_SECONDS
    if denominator == 0:
        return Fraction(0)
    return Fraction(sum(amounts[start : end + 1]) * YEAR * BPS, denominator)


def trailing_totals(
    amounts: list[int], exposures: list[int], end: int, steps: int
) -> tuple[int, int]:
    if end < 0:
        return 0, 0
    start = max(0, end - steps + 1)
    return sum(amounts[start : end + 1]), sum(exposures[start : end + 1]) * STEP_SECONDS


def observation_endpoint(last_positive_claim: int, step: int) -> int:
    if last_positive_claim < 0:
        return -1
    return step if step - last_positive_claim > STALE_STEPS else last_positive_claim


def band_rate(rate_bps: Fraction) -> int:
    return (rate_bps.numerator // rate_bps.denominator // BAND_BPS) * BAND_BPS


def metric_units(value: Fraction) -> int:
    """Round a Fraction to deterministic micro-basis-point integer units."""
    sign = -1 if value < 0 else 1
    value = abs(value)
    rounded = (value.numerator * METRIC_SCALE * 2 + value.denominator) // (2 * value.denominator)
    return sign * rounded


def floor_fraction(value: Fraction) -> int:
    return value.numerator // value.denominator


def ceil_div(numerator: int, denominator: int) -> int:
    if numerator < 0 or denominator <= 0:
        raise ValueError("ceil_div requires a non-negative numerator and positive denominator")
    return (numerator + denominator - 1) // denominator


def annualized_rate_wad(funded_atoms: int, exposure_seconds: int) -> int:
    """Exact native-atom form of floor(funded * YEAR * WAD / exposure)."""
    if exposure_seconds == 0:
        return 0
    return funded_atoms * YEAR * WAD // exposure_seconds


def obligation_rate_cap_wad(rate_exposure: int, exposure_seconds: int) -> int:
    """Exact floor(rateExposure / exposure) from the declared-rate accumulator."""
    if exposure_seconds == 0:
        return 0
    return rate_exposure // exposure_seconds


def bridge_floor_atoms(exposure_atoms: int, economic_rate_wad: int) -> int:
    """Production-equivalent ceil(exposure * rate * 14 / (WAD * 365))."""
    return ceil_div(exposure_atoms * economic_rate_wad * 14, WAD * 365)


def bps_from_wad(rate_wad: int) -> Fraction:
    return Fraction(rate_wad, WAD_PER_BPS)


def avoidance_rate(
    rates: dict[str, Fraction], exposures: dict[str, int], scale: int,
    held_last: Fraction,
) -> Fraction:
    eligible = {name: amount for name, amount in exposures.items() if amount >= MIN_AVOIDANCE_USD * scale}
    total = sum(eligible.values())
    target = total * DISCOVERY_BPS // BPS
    if target == 0:
        return held_last
    remaining = target
    weighted = 0
    for name in sorted(eligible, key=lambda n: (band_rate(rates[n]), VAULT_BY_NAME[n].address_order)):
        take = min(remaining, eligible[name])
        weighted += band_rate(rates[name]) * take
        remaining -= take
        if remaining == 0:
            break
    return held_last if remaining else Fraction(weighted, target)


def rank_order(rates: dict[str, Fraction], exposures: dict[str, int]) -> tuple[str, ...]:
    return tuple(sorted(
        (name for name, amount in exposures.items() if amount > 0),
        key=lambda name: (band_rate(rates[name]), VAULT_BY_NAME[name].address_order),
    ))


def inversion_count(left: tuple[str, ...], right: tuple[str, ...]) -> int:
    common = [name for name in left if name in set(right)]
    positions = {name: index for index, name in enumerate(right)}
    return sum(
        positions[common[i]] > positions[common[j]]
        for i in range(len(common)) for j in range(i + 1, len(common))
    )


def true_rate_bps(scenario: ScenarioSpec, venue: VenueSpec, step: int, shock_start: int) -> int:
    seasonal = SEASONAL_BPS[((step // STEPS_PER_DAY) + venue.season_phase) % len(SEASONAL_BPS)]
    ordinary = max(0, venue.base_rate_bps + seasonal)
    in_shock = shock_start <= step < shock_start + scenario.duration_steps
    if not in_shock:
        return ordinary
    if scenario.name == "abrupt_drop_recovery" and venue.vault == "beta":
        return 40
    if scenario.name == "temporary_dip" and venue.vault == "gamma":
        return 120
    if scenario.name == "missed_chunk_recovery" and venue.vault == "alpha":
        return 180
    if scenario.name == "correlated_failure" and venue.vault in ("beta", "delta"):
        return 0
    return ordinary


def claim_is_missed(scenario: ScenarioSpec, venue: VenueSpec, step: int, shock_start: int) -> bool:
    # Two global misses exercise delayed catch-up independently of the focal shock.
    if venue.key == "epsilon-1" and 118 <= step < 138:
        return True
    if scenario.name == "missed_chunk_recovery" and venue.key == "alpha-0":
        return shock_start <= step < shock_start + 12 * STEPS_PER_DAY
    if scenario.name == "correlated_failure" and venue.vault in ("beta", "delta"):
        return shock_start <= step < shock_start + 12 * STEPS_PER_DAY
    return False


def redemption_fails(scenario: ScenarioSpec, venue: VenueSpec, step: int, shock_start: int) -> bool:
    return (
        scenario.name == "correlated_failure"
        and venue.key in ("beta-0", "delta-1")
        and shock_start <= step < shock_start + 10 * STEPS_PER_DAY
    )


def demand_events(
    scenario: ScenarioSpec, step: int, shock_start: int, scale: int
) -> tuple[int, ...]:
    events: list[int] = []
    if step >= WARMUP_STEPS and step % STEPS_PER_DAY == 0:
        whole = 250_000
        if step % (7 * STEPS_PER_DAY) == 0:
            whole += 1_500_000
        if shock_start <= step < shock_start + 14 * STEPS_PER_DAY:
            whole += 500_000
        events.append(whole * scale)
    # Two same-timestamp requests prove that the first child failure's 12-hour
    # address-scoped exclusion changes the second redemption.
    if scenario.name == "correlated_failure" and step == shock_start:
        events.extend((100_000 * scale, 100_000 * scale))
    return tuple(events)


def canonical_to_native(canonical_amount: int, paired_decimals: int) -> tuple[int, int]:
    if paired_decimals > 18:
        raise ValueError("paired decimals exceed canonical CDT decimals")
    paired_scale = 10 ** (18 - paired_decimals)
    native = canonical_amount // paired_scale
    return native, canonical_amount - native * paired_scale


class World:
    def __init__(
        self, scenario: ScenarioSpec, shock_start: int, decimals: int,
        window_days: int | None, oracle_days: int, phi_mode: str,
    ) -> None:
        self.scenario = scenario
        self.shock_start = shock_start
        self.decimals = decimals
        self.scale = 10**decimals
        self.window_steps = None if window_days is None else window_days * STEPS_PER_DAY
        self.oracle_steps = oracle_days * STEPS_PER_DAY
        if phi_mode not in PHI_MODES:
            raise ValueError(f"unsupported phi mode: {phi_mode}")
        self.phi_mode = phi_mode
        self.venues: dict[str, VenueState] = {}
        for vault in VAULTS:
            remaining = vault.initial_exposure_usd * self.scale
            for index, venue in enumerate(vault.venues):
                if index + 1 == len(vault.venues):
                    exposure = remaining
                else:
                    exposure = vault.initial_exposure_usd * self.scale * venue.exposure_bps // BPS
                    remaining -= exposure
                self.venues[venue.key] = VenueState(venue, exposure)
        self.retry_at: dict[str, int] = {venue.key: 0 for venue in VENUE_SPECS}
        self.child_cursor: dict[str, int] = {vault.name: 0 for vault in VAULTS}
        self.outer_index = RedemptionBucketIndex()
        self.outer_cursor = PersistentOuterCursor()
        self.current_declared_rate: dict[str, Fraction] = {
            vault.name: Fraction(vault.declared_rate_bps) for vault in VAULTS
        }
        self.phi_rank_rate: dict[str, Fraction] = {vault.name: Fraction(0) for vault in VAULTS}
        self.phi_expires_at: dict[str, int] = {vault.name: 0 for vault in VAULTS}
        self.last_avoidance = Fraction(100)  # 1% genesis seed, not a floor

    def vault_exposures(self) -> dict[str, int]:
        return {
            vault.name: sum(self.venues[venue.key].exposure for venue in vault.venues)
            for vault in VAULTS
        }

    def prepare_step(self, step: int) -> None:
        for state in self.venues.values():
            state.exposure_history.append(state.exposure)
            declared_rate_wad = floor_fraction(
                self.current_declared_rate[state.spec.vault] * WAD_PER_BPS
            )
            state.obligation_rate_exposure_history.append(
                declared_rate_wad * state.exposure * STEP_SECONDS
            )
            generated = state.accrual.accrue(
                state.exposure,
                true_rate_bps(self.scenario, state.spec, step, self.shock_start),
                STEP_SECONDS,
            )
            state.generated_history.append(generated)
            state.funded_history.append(0)
            state.unpaid += generated
            due = step > 0 and (step - state.spec.claim_phase) % CLAIM_STEPS == 0
            if due and state.unpaid > 0 and not claim_is_missed(
                self.scenario, state.spec, step, self.shock_start
            ):
                allocation, remainder = attribute_chunk_by_exposure(
                    state.unpaid, state.exposure_history, state.unpaid_start, step
                )
                for earning_step, amount in allocation.items():
                    state.funded_history[earning_step] += amount
                state.source_held_remainder += remainder
                state.unpaid = 0
                state.unpaid_start = step + 1
                state.last_positive_claim = step

    def _child_observed_rate(self, state: VenueState, step: int) -> Fraction:
        assert self.window_steps is not None
        if state.last_positive_claim < 0:
            return Fraction(0)
        # The boundary is inclusive: exactly seven days is still fresh.
        endpoint = observation_endpoint(state.last_positive_claim, step)
        return trailing_rate(state.funded_history, state.exposure_history, endpoint, self.window_steps)

    def rates(self, step: int) -> dict[str, Fraction]:
        if self.window_steps is None:
            return self.truth_rates(step)
        result: dict[str, Fraction] = {}
        for vault in VAULTS:
            total_amount = 0
            total_exposure_seconds = 0
            for venue in vault.venues:
                state = self.venues[venue.key]
                endpoint = observation_endpoint(state.last_positive_claim, step)
                amount, exposure_seconds = trailing_totals(
                    state.funded_history, state.exposure_history, endpoint, self.window_steps
                )
                total_amount += amount
                total_exposure_seconds += exposure_seconds
            result[vault.name] = (
                Fraction(total_amount * YEAR * BPS, total_exposure_seconds)
                if total_exposure_seconds else Fraction(0)
            )
        return result

    def policy_rate_components(
        self, step: int,
    ) -> tuple[dict[str, int], dict[str, int], dict[str, int]]:
        """Return exact raw, obligation-cap, and capped WAD rates.

        The cap uses the same endpoint, trailing window, exposure-seconds, and
        declared-rate exposure intervals as the authenticated numerator. A phi
        declaration written during a route applies beginning with the next
        12-hour exposure interval, matching checkpoint-before-callback order.
        """
        assert self.window_steps is not None
        raw_rates: dict[str, int] = {}
        obligation_caps: dict[str, int] = {}
        capped_rates: dict[str, int] = {}
        for vault in VAULTS:
            funded_atoms = 0
            exposure_seconds = 0
            rate_exposure = 0
            for venue in vault.venues:
                state = self.venues[venue.key]
                endpoint = observation_endpoint(state.last_positive_claim, step)
                if endpoint < 0:
                    continue
                start = max(0, endpoint - self.window_steps + 1)
                funded_atoms += sum(state.funded_history[start : endpoint + 1])
                exposure_seconds += (
                    sum(state.exposure_history[start : endpoint + 1]) * STEP_SECONDS
                )
                rate_exposure += sum(
                    state.obligation_rate_exposure_history[start : endpoint + 1]
                )
            raw_rate = annualized_rate_wad(funded_atoms, exposure_seconds)
            obligation_cap = obligation_rate_cap_wad(rate_exposure, exposure_seconds)
            raw_rates[vault.name] = raw_rate
            obligation_caps[vault.name] = obligation_cap
            capped_rates[vault.name] = min(raw_rate, obligation_cap)
        return raw_rates, obligation_caps, capped_rates

    def truth_rates(self, step: int) -> dict[str, Fraction]:
        result: dict[str, Fraction] = {}
        for vault in VAULTS:
            total_amount = 0
            total_exposure_seconds = 0
            for venue in vault.venues:
                state = self.venues[venue.key]
                amount, exposure_seconds = trailing_totals(
                    state.generated_history, state.exposure_history, step, self.oracle_steps
                )
                total_amount += amount
                total_exposure_seconds += exposure_seconds
            result[vault.name] = (
                Fraction(total_amount * YEAR * BPS, total_exposure_seconds)
                if total_exposure_seconds else Fraction(0)
            )
        return result

    def rank_rates(self, raw_rates: dict[str, Fraction], step: int) -> dict[str, Fraction]:
        for vault in VAULTS:
            if (
                self.phi_mode == "auto_12h"
                and self.phi_expires_at[vault.name] != 0
                and step >= self.phi_expires_at[vault.name]
            ):
                self.phi_rank_rate[vault.name] = Fraction(0)
                self.phi_expires_at[vault.name] = 0
        return {
            name: max(rate, self.phi_rank_rate[name])
            for name, rate in raw_rates.items()
        }

    def _record_phi(self, vault: str, avoidance: Fraction, step: int) -> None:
        self.phi_rank_rate[vault] = avoidance
        self.current_declared_rate[vault] = avoidance
        if self.phi_mode == "auto_12h":
            self.phi_expires_at[vault] = step + 1

    def qualifies_phi(self, vault: str, assigned: int, served: int, avoidance: Fraction) -> bool:
        return assigned > served and self.current_declared_rate[vault] < avoidance

    def avoidance(self, rates: dict[str, Fraction]) -> Fraction:
        self.last_avoidance = avoidance_rate(rates, self.vault_exposures(), self.scale, self.last_avoidance)
        return self.last_avoidance

    def _venue_liquidity(self, state: VenueState, step: int) -> int:
        ordinary = state.exposure * state.spec.liquidity_bps // BPS
        if (
            self.scenario.name == "abrupt_drop_recovery"
            and state.spec.vault == "beta"
            and self.shock_start <= step < self.shock_start + self.scenario.duration_steps
        ):
            return ordinary // 4
        return ordinary

    def _serve_vault(self, vault: VaultSpec, need: int, step: int) -> tuple[int, int]:
        if need == 0:
            return 0, 0
        children = vault.venues
        start = self.child_cursor[vault.name] % len(children)
        gathered = 0
        failures = 0
        for inspected in range(len(children)):
            index = (start + inspected) % len(children)
            spec = children[index]
            state = self.venues[spec.key]
            self.child_cursor[vault.name] = (index + 1) % len(children)
            if self.retry_at[spec.key] > step:
                continue
            if redemption_fails(self.scenario, spec, step, self.shock_start):
                self.retry_at[spec.key] = step + 1  # exactly 12 hours
                failures += 1
                continue
            maximum = self._venue_liquidity(state, step)
            if maximum == 0:  # honest maxWithdraw == 0 is not a failure
                continue
            take = min(need - gathered, maximum, state.exposure)
            state.exposure -= take  # only value actually served retires exposure
            gathered += take
            if gathered >= need:
                break
        return gathered, failures

    def route(
        self, observed_rates: dict[str, Fraction], demand: int, step: int,
        avoidance: Fraction,
    ) -> RouteResult:
        allocation = {vault.name: 0 for vault in VAULTS}
        walk_rates = self.rank_rates(observed_rates, step)
        self.outer_index.sync_all(walk_rates, self.vault_exposures())
        remaining = demand
        service_calls = 0
        phi_events = 0
        child_failures = 0
        inspected = 0
        current_band: int | None = None
        bucket_need = 0
        bucket_aum = 0
        while inspected < MAX_WALK and remaining > 0:
            entry = self.outer_cursor.next_member(self.outer_index)
            if entry is None:
                break
            band, index, name = entry
            exposures = self.vault_exposures()
            if band != current_band:
                current_band = band
                bucket_need = remaining
                bucket_aum = self.outer_index.bucket_aum(band)
            inspected += 1
            assigned = (
                min(bucket_need * exposures[name] // bucket_aum, exposures[name], remaining)
                if bucket_aum else 0
            )
            if assigned == 0:
                self.outer_cursor.advance(band, index, self.outer_index.is_at(name, band, index))
                continue
            service_calls += 1
            served, failures = self._serve_vault(VAULT_BY_NAME[name], assigned, step)
            child_failures += failures
            allocation[name] += served
            remaining -= served
            if self.qualifies_phi(name, assigned, served, avoidance):
                phi_events += 1
                self._record_phi(name, avoidance, step)
                walk_rates[name] = max(observed_rates[name], self.phi_rank_rate[name])
            # Registry membership changes inside the service/phi callback and
            # therefore precede the Engine's swap-pop-safe cursor decision.
            self.outer_index.sync(name, walk_rates[name], self.vault_exposures()[name])
            self.outer_cursor.advance(band, index, self.outer_index.is_at(name, band, index))
        allocation["unserved"] = remaining
        return RouteResult(allocation, remaining, service_calls, phi_events, child_failures)

    def held_remainder(self) -> int:
        return sum(state.source_held_remainder for state in self.venues.values())


def allocation_distance(left: dict[str, int], right: dict[str, int]) -> Fraction:
    keys = set(left) | set(right)
    return Fraction(sum(abs(left.get(key, 0) - right.get(key, 0)) for key in keys), 2)


def planned_allocation(
    rates: dict[str, Fraction], exposures: dict[str, int], demand: int
) -> dict[str, int]:
    """Pure rank allocation before liquidity/service effects.

    Both vectors in the misallocation metric use the candidate world's exact
    live exposure, so 0.5*L1 isolates the estimator's placement decision from
    the separately reported liquidity consequence.
    """
    allocation = {vault.name: 0 for vault in VAULTS}
    remaining = demand
    active = [name for name, amount in exposures.items() if amount > 0]
    for band in sorted({band_rate(rates[name]) for name in active}):
        members = sorted(
            (name for name in active if band_rate(rates[name]) == band),
            key=lambda name: VAULT_BY_NAME[name].address_order,
        )
        bucket_aum = sum(exposures[name] for name in members)
        bucket_need = min(remaining, bucket_aum)
        distributed = 0
        for index, name in enumerate(members):
            if index + 1 == len(members):
                take = bucket_need - distributed
            else:
                take = bucket_need * exposures[name] // bucket_aum
                distributed += take
            take = min(take, exposures[name], remaining)
            allocation[name] += take
            remaining -= take
        if remaining == 0:
            break
    allocation["unallocated"] = remaining
    return allocation


def latency_metrics(
    oracle_series: list[dict[str, Fraction]], candidate_series: list[dict[str, Fraction]],
    scenario: ScenarioSpec, shock_start: int,
) -> tuple[Fraction, Fraction, int, int]:
    drop_values: list[Fraction] = []
    recovery_values: list[Fraction] = []
    drop_missed = 0
    recovery_missed = 0
    shock_end = shock_start + scenario.duration_steps
    for vault in scenario.affected_vaults:
        baseline = oracle_series[shock_start - 1][vault]
        drop_threshold = baseline * 3 / 5
        recovery_threshold = baseline * 9 / 10
        ref_drop = next((s for s in range(shock_start, shock_end) if oracle_series[s][vault] <= drop_threshold), None)
        cand_drop = next((s for s in range(shock_start, shock_end) if candidate_series[s][vault] <= drop_threshold), None)
        if ref_drop is not None:
            if cand_drop is None:
                drop_missed += 1
                drop_values.append(Fraction(shock_end - ref_drop, STEPS_PER_DAY))
            else:
                drop_values.append(abs(Fraction(cand_drop - ref_drop, STEPS_PER_DAY)))
        ref_recovery = next((s for s in range(shock_end, HORIZON_STEPS) if oracle_series[s][vault] >= recovery_threshold), None)
        cand_recovery = next((s for s in range(shock_end, HORIZON_STEPS) if candidate_series[s][vault] >= recovery_threshold), None)
        if ref_recovery is not None:
            if cand_recovery is None:
                recovery_missed += 1
                recovery_values.append(Fraction(HORIZON_STEPS - ref_recovery, STEPS_PER_DAY))
            else:
                recovery_values.append(abs(Fraction(cand_recovery - ref_recovery, STEPS_PER_DAY)))
    drop = sum(drop_values, Fraction(0)) / len(drop_values) if drop_values else Fraction(0)
    recovery = sum(recovery_values, Fraction(0)) / len(recovery_values) if recovery_values else Fraction(0)
    return drop, recovery, drop_missed, recovery_missed


def simulate_case(
    scenario: ScenarioSpec, shock_offset: int, window_days: int,
    oracle_days: int, decimals: int, phi_mode: str,
) -> dict[str, str]:
    shock_start = BASE_SHOCK_STEP + shock_offset
    candidate = World(scenario, shock_start, decimals, window_days, oracle_days, phi_mode)
    reference = World(scenario, shock_start, decimals, None, oracle_days, phi_mode)
    fixed_candidate = World(scenario, shock_start, decimals, window_days, oracle_days, phi_mode)
    scale = 10**decimals
    rate_signed_units = 0
    rate_absolute_units = 0
    rate_weight = 0
    worst_rate_units = 0
    avoidance_signed_units = 0
    avoidance_absolute_units = 0
    scored_steps = 0
    rank_days = Fraction(0)
    inversion_pair_days = Fraction(0)
    avoidance_threshold_days = Fraction(0)
    total_demand = 0
    misallocated = Fraction(0)
    unserved = 0
    reference_unserved = 0
    service_calls = reference_calls = 0
    phi_events = reference_phi = 0
    child_failures = reference_child_failures = 0
    fixed_rate_absolute_units = 0
    fixed_rate_weight = 0
    fixed_rank_days = Fraction(0)
    fixed_misallocated = Fraction(0)
    cap_binding_exposure = 0
    policy_total_exposure = 0
    cap_binding_vault_days = Fraction(0)
    policy_rank_days = Fraction(0)
    policy_inversion_pair_days = Fraction(0)
    policy_avoidance_days = Fraction(0)
    policy_placement = Fraction(0)
    policy_placement_events = 0
    depth_curve_placement_sum = Fraction(0)
    max_depth_curve_placement = Fraction(0)
    placement_counterexample: tuple[int, int, tuple[str, ...], tuple[str, ...]] | None = None
    raw_bridge_floor_sum = 0
    capped_bridge_floor_sum = 0
    max_bridge_floor_delta = 0
    counterexample: tuple[int, str, int, int, int, int, int] | None = None
    oracle_series: list[dict[str, Fraction]] = []
    candidate_series: list[dict[str, Fraction]] = []
    oracle_last_avoidance = Fraction(100)
    raw_policy_last_avoidance = Fraction(100)
    capped_policy_last_avoidance = Fraction(100)

    for step in range(HORIZON_STEPS):
        candidate.prepare_step(step)
        reference.prepare_step(step)
        fixed_candidate.prepare_step(step)
        candidate_rates = candidate.rates(step)
        oracle_rates = candidate.truth_rates(step)
        reference_rates = reference.rates(step)
        fixed_rates = fixed_candidate.rates(step)
        fixed_oracle_rates = fixed_candidate.truth_rates(step)
        raw_rate_wads, obligation_cap_wads, capped_rate_wads = (
            candidate.policy_rate_components(step)
        )
        raw_policy_rates = {
            name: bps_from_wad(rate) for name, rate in raw_rate_wads.items()
        }
        capped_policy_rates = {
            name: bps_from_wad(rate) for name, rate in capped_rate_wads.items()
        }
        candidate_rank_rates = candidate.rank_rates(candidate_rates, step)
        oracle_rank_rates = candidate.rank_rates(oracle_rates, step)
        reference_rank_rates = reference.rank_rates(reference_rates, step)
        candidate_avoidance = candidate.avoidance(candidate_rank_rates)
        reference_avoidance = reference.avoidance(reference_rank_rates)
        candidate_series.append(candidate_rates)
        oracle_series.append(oracle_rates)

        if step >= WARMUP_STEPS:
            exposures = candidate.vault_exposures()
            raw_policy_rank_rates = candidate.rank_rates(raw_policy_rates, step)
            capped_policy_rank_rates = candidate.rank_rates(capped_policy_rates, step)
            for name, exposure in exposures.items():
                error_units = metric_units(candidate_rates[name] - oracle_rates[name])
                weight = exposure * STEP_SECONDS
                rate_signed_units += error_units * weight
                rate_absolute_units += abs(error_units) * weight
                rate_weight += weight
                worst_rate_units = max(worst_rate_units, abs(error_units))
                policy_total_exposure += exposure * STEP_SECONDS
                if raw_rate_wads[name] > obligation_cap_wads[name]:
                    cap_binding_exposure += exposure * STEP_SECONDS
                    cap_binding_vault_days += Fraction(1, STEPS_PER_DAY)
                raw_floor = bridge_floor_atoms(exposure, raw_rate_wads[name])
                capped_floor = bridge_floor_atoms(exposure, capped_rate_wads[name])
                raw_bridge_floor_sum += raw_floor
                capped_bridge_floor_sum += capped_floor
                floor_delta = raw_floor - capped_floor
                if (
                    floor_delta > max_bridge_floor_delta
                    or (
                        floor_delta == max_bridge_floor_delta
                        and floor_delta > 0
                        and (
                            counterexample is None
                            or (step, VAULT_BY_NAME[name].address_order)
                            < (counterexample[0], VAULT_BY_NAME[counterexample[1]].address_order)
                        )
                    )
                ):
                    max_bridge_floor_delta = floor_delta
                    counterexample = (
                        step, name, raw_rate_wads[name], obligation_cap_wads[name],
                        capped_rate_wads[name], raw_floor, capped_floor,
                    )
            scored_steps += 1
            cand_order = rank_order(candidate_rank_rates, exposures)
            ref_order_for_candidate = rank_order(oracle_rank_rates, exposures)
            inversions = inversion_count(cand_order, ref_order_for_candidate)
            if inversions:
                rank_days += Fraction(1, STEPS_PER_DAY)
                inversion_pair_days += Fraction(inversions, STEPS_PER_DAY)
            policy_inversions = inversion_count(
                rank_order(raw_policy_rank_rates, exposures),
                rank_order(capped_policy_rank_rates, exposures),
            )
            raw_policy_order = rank_order(raw_policy_rank_rates, exposures)
            capped_policy_order = rank_order(capped_policy_rank_rates, exposures)
            if raw_policy_order != capped_policy_order:
                policy_rank_days += Fraction(1, STEPS_PER_DAY)
            policy_inversion_pair_days += Fraction(policy_inversions, STEPS_PER_DAY)
            total_live_exposure = sum(exposures.values())
            step_depth_distance = Fraction(0)
            for depth_bps in PLACEMENT_DEPTH_BPS:
                depth_demand = total_live_exposure * depth_bps // BPS
                depth_distance = allocation_distance(
                    planned_allocation(raw_policy_rank_rates, exposures, depth_demand),
                    planned_allocation(capped_policy_rank_rates, exposures, depth_demand),
                )
                step_depth_distance += depth_distance
                if depth_distance > max_depth_curve_placement:
                    max_depth_curve_placement = depth_distance
                    placement_counterexample = (
                        step, depth_bps, raw_policy_order, capped_policy_order
                    )
            depth_curve_placement_sum += step_depth_distance / len(PLACEMENT_DEPTH_BPS)
            raw_policy_last_avoidance = avoidance_rate(
                raw_policy_rank_rates, exposures, scale, raw_policy_last_avoidance
            )
            capped_policy_last_avoidance = avoidance_rate(
                capped_policy_rank_rates, exposures, scale, capped_policy_last_avoidance
            )
            if band_rate(raw_policy_last_avoidance) != band_rate(capped_policy_last_avoidance):
                policy_avoidance_days += Fraction(1, STEPS_PER_DAY)
            oracle_last_avoidance = avoidance_rate(
                oracle_rank_rates, exposures, scale, oracle_last_avoidance
            )
            avoidance_error_units = metric_units(candidate_avoidance - oracle_last_avoidance)
            avoidance_signed_units += avoidance_error_units
            avoidance_absolute_units += abs(avoidance_error_units)
            if abs(avoidance_error_units) >= BAND_BPS * METRIC_SCALE:
                avoidance_threshold_days += Fraction(1, STEPS_PER_DAY)

            fixed_exposures = fixed_candidate.vault_exposures()
            for name, exposure in fixed_exposures.items():
                fixed_error_units = metric_units(fixed_rates[name] - fixed_oracle_rates[name])
                fixed_weight = exposure * STEP_SECONDS
                fixed_rate_absolute_units += abs(fixed_error_units) * fixed_weight
                fixed_rate_weight += fixed_weight
            if inversion_count(
                rank_order(fixed_rates, fixed_exposures),
                rank_order(fixed_oracle_rates, fixed_exposures),
            ):
                fixed_rank_days += Fraction(1, STEPS_PER_DAY)

        for demand in demand_events(scenario, step, shock_start, scale):
            total_demand += demand
            # A prior same-timestamp request may have latched phi. Re-read the
            # target rank and avoidance state before each external redemption.
            candidate_rank_rates = candidate.rank_rates(candidate_rates, step)
            oracle_rank_rates = candidate.rank_rates(oracle_rates, step)
            reference_rank_rates = reference.rank_rates(reference_rates, step)
            candidate_avoidance = candidate.avoidance(candidate_rank_rates)
            reference_avoidance = reference.avoidance(reference_rank_rates)
            live_for_metric = candidate.vault_exposures()
            raw_policy_rank_rates = candidate.rank_rates(raw_policy_rates, step)
            capped_policy_rank_rates = candidate.rank_rates(capped_policy_rates, step)
            policy_distance = allocation_distance(
                planned_allocation(raw_policy_rank_rates, live_for_metric, demand),
                planned_allocation(capped_policy_rank_rates, live_for_metric, demand),
            )
            policy_placement += policy_distance
            if policy_distance > 0:
                policy_placement_events += 1
            candidate_plan = planned_allocation(candidate_rank_rates, live_for_metric, demand)
            oracle_plan = planned_allocation(oracle_rank_rates, live_for_metric, demand)
            misallocated += allocation_distance(candidate_plan, oracle_plan)
            fixed_exposures = fixed_candidate.vault_exposures()
            fixed_misallocated += allocation_distance(
                planned_allocation(fixed_rates, fixed_exposures, demand),
                planned_allocation(fixed_oracle_rates, fixed_exposures, demand),
            )
            cand_route = candidate.route(candidate_rates, demand, step, candidate_avoidance)
            ref_route = reference.route(reference_rates, demand, step, reference_avoidance)
            unserved += cand_route.unserved
            reference_unserved += ref_route.unserved
            service_calls += cand_route.service_calls
            reference_calls += ref_route.service_calls
            phi_events += cand_route.phi_events
            reference_phi += ref_route.phi_events
            child_failures += cand_route.child_failures
            reference_child_failures += ref_route.child_failures

    drop, recovery, drop_missed, recovery_missed = latency_metrics(
        oracle_series, candidate_series, scenario, shock_start
    )
    scored_day_count = Fraction(scored_steps, STEPS_PER_DAY)
    row = empty_row("scenario", scenario.name)
    row.update({
        "shock_offset_hours": str(shock_offset * STEP_SECONDS // 3_600),
        "window_days": str(window_days),
        "phi_mode": phi_mode,
        "oracle_days": str(oracle_days),
        "decimals": str(decimals),
        "scored_days": fraction_str(scored_day_count),
        "demand_usd": fraction_str(Fraction(total_demand, scale)),
        "misallocated_usd": fraction_str(misallocated / scale),
        "misallocation_pct_demand": fraction_str(misallocated * 100 / total_demand if total_demand else 0),
        "unserved_usd": fraction_str(Fraction(unserved, scale)),
        "reference_unserved_usd": fraction_str(Fraction(reference_unserved, scale)),
        "excess_unserved_usd": fraction_str(Fraction(unserved - reference_unserved, scale)),
        "fixed_path_misallocated_usd": fraction_str(fixed_misallocated / scale),
        "fixed_path_absolute_rate_error_bps": fraction_str(
            Fraction(fixed_rate_absolute_units, fixed_rate_weight * METRIC_SCALE) if fixed_rate_weight else 0
        ),
        "fixed_path_incorrect_rank_days": fraction_str(fixed_rank_days),
        "signed_rate_error_bps": fraction_str(Fraction(rate_signed_units, rate_weight * METRIC_SCALE) if rate_weight else 0),
        "absolute_rate_error_bps": fraction_str(Fraction(rate_absolute_units, rate_weight * METRIC_SCALE) if rate_weight else 0),
        "worst_absolute_rate_error_bps": fraction_str(Fraction(worst_rate_units, METRIC_SCALE)),
        "incorrect_rank_days": fraction_str(rank_days),
        "rank_inversion_pair_days": fraction_str(inversion_pair_days),
        "avoidance_threshold_error_days": fraction_str(avoidance_threshold_days),
        "signed_avoidance_error_bps": fraction_str(Fraction(avoidance_signed_units, scored_steps * METRIC_SCALE) if scored_steps else 0),
        "absolute_avoidance_error_bps": fraction_str(Fraction(avoidance_absolute_units, scored_steps * METRIC_SCALE) if scored_steps else 0),
        "drop_latency_days": fraction_str(drop),
        "recovery_latency_days": fraction_str(recovery),
        "drop_missed": str(drop_missed),
        "recovery_missed": str(recovery_missed),
        "service_call_events": str(service_calls),
        "reference_service_call_events": str(reference_calls),
        "extra_service_call_events": str(service_calls - reference_calls),
        "phi_events": str(phi_events),
        "reference_phi_events": str(reference_phi),
        "extra_phi_events": str(phi_events - reference_phi),
        "child_failure_events": str(child_failures),
        "reference_child_failure_events": str(reference_child_failures),
        "source_held_remainder_atoms": str(candidate.held_remainder()),
        "reference_source_held_remainder_atoms": str(reference.held_remainder()),
        "policy_cap_source": "exposure-weighted declared/phi series",
        "cap_binding_exposure_pct": fraction_str(
            Fraction(cap_binding_exposure * 100, policy_total_exposure)
            if policy_total_exposure else 0
        ),
        "cap_binding_vault_days": fraction_str(cap_binding_vault_days),
        "raw_vs_capped_rank_days": fraction_str(policy_rank_days),
        "raw_vs_capped_rank_inversion_pair_days": fraction_str(policy_inversion_pair_days),
        "raw_vs_capped_avoidance_days": fraction_str(policy_avoidance_days),
        "raw_vs_capped_placement_usd": fraction_str(policy_placement / scale),
        "raw_vs_capped_placement_events": str(policy_placement_events),
        "mean_depth_curve_placement_usd": fraction_str(
            depth_curve_placement_sum / (scored_steps * scale) if scored_steps else 0
        ),
        "max_depth_curve_placement_usd": fraction_str(max_depth_curve_placement / scale),
        "mean_raw_bridge_floor_usd": fraction_str(
            Fraction(raw_bridge_floor_sum, scored_steps * scale) if scored_steps else 0
        ),
        "mean_capped_bridge_floor_usd": fraction_str(
            Fraction(capped_bridge_floor_sum, scored_steps * scale) if scored_steps else 0
        ),
        "mean_bridge_floor_delta_usd": fraction_str(
            Fraction(raw_bridge_floor_sum - capped_bridge_floor_sum, scored_steps * scale)
            if scored_steps else 0
        ),
        "max_bridge_floor_delta_usd": fraction_str(Fraction(max_bridge_floor_delta, scale)),
        "note": scenario.note,
    })
    if counterexample is not None:
        example_step, example_vault, raw_wad, cap_wad, capped_wad, raw_floor, capped_floor = counterexample
        row.update({
            "counterexample_step": str(example_step),
            "counterexample_vault": example_vault,
            "counterexample_raw_rate_bps": fraction_str(bps_from_wad(raw_wad)),
            "counterexample_obligation_cap_bps": fraction_str(bps_from_wad(cap_wad)),
            "counterexample_capped_rate_bps": fraction_str(bps_from_wad(capped_wad)),
            "counterexample_raw_rank_band_bps": str(band_rate(bps_from_wad(raw_wad))),
            "counterexample_capped_rank_band_bps": str(band_rate(bps_from_wad(capped_wad))),
            "counterexample_raw_bridge_floor_usd": fraction_str(Fraction(raw_floor, scale)),
            "counterexample_capped_bridge_floor_usd": fraction_str(Fraction(capped_floor, scale)),
        })
    if placement_counterexample is not None:
        placement_step, placement_depth_bps, raw_order, capped_order = placement_counterexample
        row.update({
            "placement_counterexample_step": str(placement_step),
            "placement_counterexample_depth_pct": fraction_str(
                Fraction(placement_depth_bps * 100, BPS)
            ),
            "placement_counterexample_raw_order": ">".join(raw_order),
            "placement_counterexample_capped_order": ">".join(capped_order),
        })
    return row


def aggregate_rows(rows: list[dict[str, str]]) -> list[dict[str, str]]:
    result: list[dict[str, str]] = []
    metric_names = (
        "misallocated_usd", "unserved_usd", "reference_unserved_usd", "excess_unserved_usd",
        "fixed_path_misallocated_usd", "fixed_path_absolute_rate_error_bps",
        "fixed_path_incorrect_rank_days",
        "signed_rate_error_bps", "absolute_rate_error_bps", "worst_absolute_rate_error_bps",
        "incorrect_rank_days", "rank_inversion_pair_days", "avoidance_threshold_error_days",
        "signed_avoidance_error_bps", "absolute_avoidance_error_bps",
        "drop_latency_days", "recovery_latency_days",
        "cap_binding_exposure_pct", "cap_binding_vault_days",
        "raw_vs_capped_rank_days", "raw_vs_capped_rank_inversion_pair_days",
        "raw_vs_capped_avoidance_days", "raw_vs_capped_placement_usd",
        "mean_depth_curve_placement_usd",
        "mean_raw_bridge_floor_usd", "mean_capped_bridge_floor_usd",
        "mean_bridge_floor_delta_usd",
    )
    for phi_mode in PHI_MODES:
        for oracle_days in ORACLE_DAYS:
            for window_days in WINDOW_DAYS:
                group = [
                    r for r in rows
                    if r["phi_mode"] == phi_mode
                    and r["oracle_days"] == str(oracle_days)
                    and r["window_days"] == str(window_days)
                ]
                assert len(group) == len(SCENARIOS) * len(SHOCK_OFFSETS) * len(DECIMALS)
                aggregate = empty_row("aggregate_mean", "equal_scenario_mean")
                aggregate.update({
                    "window_days": str(window_days), "phi_mode": phi_mode,
                    "oracle_days": str(oracle_days), "decimals": "6",
                    "scored_days": group[0]["scored_days"],
                    "demand_usd": fraction_str(sum(Fraction(r["demand_usd"]) for r in group) / len(group)),
                    "policy_cap_source": "exposure-weighted declared/phi series",
                })
                for metric in metric_names:
                    aggregate[metric] = fraction_str(sum(Fraction(r[metric]) for r in group) / len(group))
                for metric in ("service_call_events", "reference_service_call_events", "extra_service_call_events",
                               "phi_events", "reference_phi_events", "extra_phi_events",
                               "child_failure_events", "reference_child_failure_events", "drop_missed", "recovery_missed"):
                    aggregate[metric] = fraction_str(sum(Fraction(r[metric]) for r in group) / len(group))
                aggregate["raw_vs_capped_placement_events"] = fraction_str(
                    sum(Fraction(r["raw_vs_capped_placement_events"]) for r in group) / len(group)
                )
                aggregate["misallocation_pct_demand"] = fraction_str(
                    Fraction(aggregate["misallocated_usd"]) * 100 / Fraction(aggregate["demand_usd"])
                )
                aggregate["note"] = f"equal mean across {len(group)} scenario/offset cases"
                result.append(aggregate)

                worst = empty_row("aggregate_worst", "worst_case")
                worst.update({
                    "window_days": str(window_days), "phi_mode": phi_mode,
                    "oracle_days": str(oracle_days), "decimals": "6",
                })
                for metric in metric_names:
                    worst[metric] = fraction_str(max(Fraction(r[metric]) for r in group))
                worst["misallocation_pct_demand"] = fraction_str(
                    max(Fraction(r["misallocation_pct_demand"]) for r in group)
                )
                worst["note"] = f"maximum across {len(group)} raw cases; signed maxima are directional"
                result.append(worst)
    return result


def family_rows(rows: list[dict[str, str]]) -> list[dict[str, str]]:
    """Keep each scenario family visible so owners can reweight the corpus."""
    result: list[dict[str, str]] = []
    metrics = (
        "misallocated_usd", "unserved_usd", "reference_unserved_usd", "excess_unserved_usd",
        "fixed_path_misallocated_usd", "fixed_path_absolute_rate_error_bps",
        "fixed_path_incorrect_rank_days", "signed_rate_error_bps", "absolute_rate_error_bps",
        "incorrect_rank_days", "avoidance_threshold_error_days", "drop_latency_days",
        "recovery_latency_days", "cap_binding_exposure_pct", "cap_binding_vault_days",
        "raw_vs_capped_rank_days", "raw_vs_capped_rank_inversion_pair_days",
        "raw_vs_capped_avoidance_days", "raw_vs_capped_placement_usd",
        "mean_depth_curve_placement_usd",
        "mean_raw_bridge_floor_usd", "mean_capped_bridge_floor_usd",
        "mean_bridge_floor_delta_usd",
    )
    for scenario in SCENARIOS:
        for phi_mode in PHI_MODES:
            for oracle_days in ORACLE_DAYS:
                for window_days in WINDOW_DAYS:
                    group = [
                        row for row in rows
                        if row["scenario"] == scenario.name
                        and row["phi_mode"] == phi_mode
                        and row["oracle_days"] == str(oracle_days)
                        and row["window_days"] == str(window_days)
                    ]
                    assert len(group) == len(SHOCK_OFFSETS) * len(DECIMALS)
                    row = empty_row("family_mean", scenario.name)
                    row.update({
                        "window_days": str(window_days), "phi_mode": phi_mode,
                        "oracle_days": str(oracle_days), "decimals": "6",
                        "scored_days": group[0]["scored_days"],
                        "demand_usd": fraction_str(
                            sum(Fraction(item["demand_usd"]) for item in group) / len(group)
                        ),
                        "policy_cap_source": "exposure-weighted declared/phi series",
                        "note": f"equal mean across {len(group)} shock offsets",
                    })
                    for metric in metrics:
                        row[metric] = fraction_str(
                            sum(Fraction(item[metric]) for item in group) / len(group)
                        )
                    row["misallocation_pct_demand"] = fraction_str(
                        Fraction(row["misallocated_usd"]) * 100 / Fraction(row["demand_usd"])
                    )
                    row["raw_vs_capped_placement_events"] = fraction_str(
                        sum(Fraction(item["raw_vs_capped_placement_events"]) for item in group)
                        / len(group)
                    )
                    result.append(row)
    return result


def weighting_rows(rows: list[dict[str, str]]) -> list[dict[str, str]]:
    """Solve the temporary-dip share at which 35d weakly beats 14d."""
    genuine = {"abrupt_drop_recovery", "missed_chunk_recovery", "correlated_failure"}
    noisy = {"temporary_dip"}
    thresholds: dict[str, Fraction | None] = {}
    result: list[dict[str, str]] = []
    for metric in ("misallocated_usd", "incorrect_rank_days"):
        means: dict[tuple[str, int], Fraction] = {}
        for family_name, family_set in (("genuine", genuine), ("noisy", noisy)):
            for window in (14, 35):
                group = [
                    Fraction(row[metric]) for row in rows
                    if row["scenario"] in family_set and row["window_days"] == str(window)
                ]
                means[(family_name, window)] = sum(group, Fraction(0)) / len(group)
        genuine_delta = means[("genuine", 35)] - means[("genuine", 14)]
        noisy_delta = means[("noisy", 35)] - means[("noisy", 14)]
        if genuine_delta <= 0:
            threshold: Fraction | None = Fraction(0)
            note = "35d already weakly beats 14d at zero noisy-family weight"
        elif noisy_delta >= 0:
            threshold = None
            note = "35d does not beat 14d for any 0%-100% noisy-family weight"
        else:
            threshold = genuine_delta / (genuine_delta - noisy_delta)
            note = "35d weakly beats 14d at and above this noisy-family weight"
        thresholds[metric] = threshold
        row = empty_row("weight_threshold", "temporary_vs_sustained_genuine")
        row.update({
            "window_days": "14_vs_35", "phi_mode": "auto_12h,sticky",
            "oracle_days": "1,7,14", "decimals": "6", "weight_metric": metric,
            "genuine_14": fraction_str(means[("genuine", 14)]),
            "genuine_35": fraction_str(means[("genuine", 35)]),
            "noisy_14": fraction_str(means[("noisy", 14)]),
            "noisy_35": fraction_str(means[("noisy", 35)]),
            "noise_weight_threshold_pct": (
                fraction_str(threshold * 100) if threshold is not None else ">100"
            ),
            "note": f"temporary_dip only is noisy; {note}",
        })
        result.append(row)
    if all(threshold is not None for threshold in thresholds.values()):
        joint = max(threshold for threshold in thresholds.values() if threshold is not None)
        joint_text = fraction_str(joint * 100)
        note = "35d weakly beats 14d on both placement and rank at and above this share"
    else:
        joint_text = ">100"
        note = "no 0%-100% noisy-family weight makes 35d beat 14d on both metrics"
    joint_row = empty_row("weight_threshold", "temporary_vs_sustained_genuine")
    joint_row.update({
        "window_days": "14_vs_35", "phi_mode": "auto_12h,sticky",
        "oracle_days": "1,7,14", "decimals": "6", "weight_metric": "placement_and_rank",
        "noise_weight_threshold_pct": joint_text,
        "note": f"temporary_dip only is noisy; {note}",
    })
    result.append(joint_row)
    return result


def pareto_rows(aggregates: list[dict[str, str]]) -> list[dict[str, str]]:
    means = [row for row in aggregates if row["row_type"] == "aggregate_mean"]
    overall: dict[int, dict[str, Fraction]] = {}
    for window in WINDOW_DAYS:
        group = [row for row in means if row["window_days"] == str(window)]
        overall[window] = {
            metric: sum(Fraction(row[metric]) for row in group) / len(group)
            for metric in PRIMARY_METRICS
        }
    dominated: set[int] = set()
    for left in WINDOW_DAYS:
        for right in WINDOW_DAYS:
            if left == right:
                continue
            weak = all(overall[right][metric] <= overall[left][metric] for metric in PRIMARY_METRICS)
            strict = any(overall[right][metric] < overall[left][metric] for metric in PRIMARY_METRICS)
            if weak and strict:
                dominated.add(left)
    frontier = [window for window in WINDOW_DAYS if window not in dominated]
    selected = str(frontier[0]) if len(frontier) == 1 else ""
    result: list[dict[str, str]] = []
    for window in WINDOW_DAYS:
        row = empty_row("decision", "equal_oracle_mean")
        row.update({
            "window_days": str(window), "phi_mode": "auto_12h,sticky",
            "oracle_days": "1,7,14", "decimals": "6",
            "selection": "selected" if selected == str(window) else ("pareto" if window in frontier else "dominated"),
            "note": (
                "selected only by pre-registered all-primary-metric dominance"
                if selected == str(window)
                else (
                    f"dominated under equal-weight aggregate; frontier={','.join(map(str, frontier))}; "
                    "consult weight_threshold rows"
                )
            ),
        })
        for metric in PRIMARY_METRICS:
            row[metric] = fraction_str(overall[window][metric])
        result.append(row)
    return result


def build_rows() -> list[dict[str, str]]:
    raw = [
        simulate_case(scenario, offset, window, oracle, decimals, phi_mode)
        for scenario in SCENARIOS
        for offset in SHOCK_OFFSETS
        for oracle in ORACLE_DAYS
        for window in WINDOW_DAYS
        for decimals in DECIMALS
        for phi_mode in PHI_MODES
    ]
    aggregates = aggregate_rows(raw)
    return raw + family_rows(raw) + aggregates + weighting_rows(raw) + pareto_rows(aggregates)


def csv_bytes(rows: list[dict[str, str]]) -> bytes:
    stream = io.StringIO(newline="")
    writer = csv.DictWriter(stream, fieldnames=FIELDS, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return stream.getvalue().encode("utf-8")


def run_self_tests() -> int:
    global _CACHED_ROWS
    if not __debug__:
        raise RuntimeError("self-tests require assertions")
    tests = 0
    rng = Random(0x0B5E7ED)
    for decimals in DECIMAL_SELF_TESTS:
        for _ in range(200):
            atoms = rng.randrange(1, 10_000_000 * 10**decimals)
            rate = rng.randrange(0, 2_001)
            spans = [rng.randrange(1, 5 * DAY) for _ in range(rng.randrange(1, 20))]
            accrual = IntegerAccrual()
            partitioned = sum(accrual.accrue(atoms, rate, span) for span in spans)
            aggregate, remainder = divmod(atoms * rate * sum(spans), YEAR * BPS)
            assert partitioned == aggregate and accrual.remainder == remainder
    tests += 1

    # Native-atom rate and 14-day coverage arithmetic use the same floor/ceil
    # order as the proposed accumulator and production bridge requirement.
    funded = 123_456_789
    exposure_seconds = 987_654_321
    assert annualized_rate_wad(funded, exposure_seconds) == funded * YEAR * WAD // exposure_seconds
    assert obligation_rate_cap_wad(17 * exposure_seconds + 3, exposure_seconds) == 17
    assert bridge_floor_atoms(1_000_001, 5 * WAD_PER_BPS) == ceil_div(
        1_000_001 * 5 * WAD_PER_BPS * 14, WAD * 365
    )
    tests += 1

    # Obligation-rate exposure is partition invariant under an unchanged
    # declaration, and the cap binds only the economic publication.
    declared_wad = 500 * WAD_PER_BPS
    spans = ((2_000_000, DAY), (1_000_000, 3 * DAY), (4_000_000, 2 * DAY))
    accumulated_exposure = sum(exposure * seconds for exposure, seconds in spans)
    accumulated_rate_exposure = sum(
        declared_wad * exposure * seconds for exposure, seconds in spans
    )
    cap_wad = obligation_rate_cap_wad(accumulated_rate_exposure, accumulated_exposure)
    assert cap_wad == declared_wad
    assert min(800 * WAD_PER_BPS, cap_wad) == declared_wad
    assert min(400 * WAD_PER_BPS, cap_wad) == 400 * WAD_PER_BPS
    tests += 1

    allocation, held = attribute_chunk_by_exposure(401, [100, 300], 0, 1)
    assert allocation == {0: 100, 1: 300} and held == 1
    tests += 1

    grace = OneTimeCalendarGrace(0)
    assert grace.free_exposure_steps(1, 6 * STEPS_PER_DAY) == 12
    assert grace.free_exposure_steps(10_000, 7 * STEPS_PER_DAY) == 20_000
    assert grace.free_exposure_steps(10_000, 30 * STEPS_PER_DAY) == 0
    tests += 1

    # Cheapest 9% uses floor bands and a partial boundary fill.
    rates = {"alpha": Fraction(11), "beta": Fraction(19), "gamma": Fraction(100), "delta": Fraction(100), "epsilon": Fraction(100)}
    exposures = {"alpha": 4_000, "beta": 5_000, "gamma": 30_000, "delta": 30_000, "epsilon": 31_000}
    assert avoidance_rate(rates, exposures, 1, Fraction(100)) == Fraction(10 * 4_000 + 10 * 5_000, 9_000)
    tests += 1

    # Misallocation is exactly half the L1 allocation distance. Planned vectors
    # include an unallocated bucket so both conserve the same external demand.
    left = {"alpha": 70, "beta": 20, "unserved": 10}
    right = {"alpha": 50, "beta": 50, "unserved": 0}
    assert allocation_distance(left, right) == 30
    plan = planned_allocation(
        {name: Fraction(index * 10) for index, name in enumerate(VAULT_BY_NAME, 1)},
        {name: 100 for name in VAULT_BY_NAME},
        250,
    )
    assert sum(plan.values()) == 250 and plan["unallocated"] == 0
    tests += 1

    # A shallow demand can miss a real rank change, while a declared depth
    # curve exposes the downstream placement difference on the same exposures.
    raw_order_rates = {"alpha": Fraction(100), "beta": Fraction(200), "gamma": Fraction(300),
                       "delta": Fraction(400), "epsilon": Fraction(500)}
    capped_order_rates = dict(raw_order_rates)
    capped_order_rates["gamma"] = Fraction(150)
    equal_exposures = {name: 100 for name in VAULT_BY_NAME}
    assert allocation_distance(
        planned_allocation(raw_order_rates, equal_exposures, 50),
        planned_allocation(capped_order_rates, equal_exposures, 50),
    ) == 0
    assert allocation_distance(
        planned_allocation(raw_order_rates, equal_exposures, 250),
        planned_allocation(capped_order_rates, equal_exposures, 250),
    ) == 50
    tests += 1

    # Inclusive seven-day staleness: endpoint freezes through exactly 7d and
    # advances one step later so zero-funded exposure enters the window.
    funded = [100] + [0] * 20
    exposure = [1] * len(funded)
    assert observation_endpoint(0, 14) == 0
    assert observation_endpoint(0, 15) == 15
    frozen = trailing_rate(funded, exposure, observation_endpoint(0, 13), 14)
    at_boundary = trailing_rate(funded, exposure, observation_endpoint(0, 14), 14)
    after_boundary = trailing_rate(funded, exposure, observation_endpoint(0, 15), 14)
    assert frozen == at_boundary and after_boundary == 0
    tests += 1

    # A failure is keyed to one child and lasts exactly one 12h step. Honest
    # zero liquidity is not recorded as a failure. A second redemption in the
    # same retry interval skips the failed address but still reaches siblings.
    scenario = next(s for s in SCENARIOS if s.name == "correlated_failure")
    world = World(scenario, BASE_SHOCK_STEP, 6, 14, 7, "auto_12h")
    beta0 = world.venues["beta-0"]
    beta1 = world.venues["beta-1"]
    assert redemption_fails(scenario, beta0.spec, BASE_SHOCK_STEP, BASE_SHOCK_STEP)
    assert not redemption_fails(scenario, beta1.spec, BASE_SHOCK_STEP, BASE_SHOCK_STEP)
    world.retry_at["beta-0"] = BASE_SHOCK_STEP + 1
    assert world.retry_at["beta-0"] > BASE_SHOCK_STEP
    assert world.retry_at["beta-0"] <= BASE_SHOCK_STEP + 1
    tests += 1

    # Only actually served value retires exposure.
    for step in range(BASE_SHOCK_STEP + 1):
        world.prepare_step(step)
    before = world.vault_exposures()["alpha"]
    got, _ = world._serve_vault(VAULT_BY_NAME["alpha"], 10_000 * world.scale, BASE_SHOCK_STEP)
    after = world.vault_exposures()["alpha"]
    assert before - after == got and got > 0
    tests += 1

    world.child_cursor["beta"] = 0
    before_beta0 = beta0.exposure
    before_beta1 = beta1.exposure
    world.retry_at["beta-0"] = 0
    first_served, first_failures = world._serve_vault(
        VAULT_BY_NAME["beta"], 100_000 * world.scale, BASE_SHOCK_STEP
    )
    second_served, second_failures = world._serve_vault(
        VAULT_BY_NAME["beta"], 100_000 * world.scale, BASE_SHOCK_STEP
    )
    assert first_failures == 1 and second_failures == 0
    assert first_served > 0 and second_served > 0
    assert beta0.exposure == before_beta0
    assert beta1.exposure == before_beta1 - first_served - second_served
    tests += 1

    # The outer cursor carries its exact same-band index across MAX_WALK and
    # resets only after a later call observes exhaustion (production no-wrap).
    names = [f"vault-{index:02d}" for index in range(40)]
    synthetic_index = RedemptionBucketIndex()
    for name in names:
        synthetic_index.sync(name, Fraction(123), 1)
    cursor = PersistentOuterCursor()
    seen: list[str] = []
    for _ in range(MAX_WALK):
        entry = cursor.next_member(synthetic_index)
        assert entry is not None
        band, index, name = entry
        seen.append(name)
        cursor.advance(band, index, True)
    assert seen == names[:MAX_WALK] and cursor.index == MAX_WALK
    entry = cursor.next_member(synthetic_index)
    assert entry is not None and entry[2] == names[MAX_WALK]
    band, index, _ = entry
    synthetic_index.sync(names[MAX_WALK], Fraction(123), 0)
    cursor.advance(band, index, False)
    entry = cursor.next_member(synthetic_index)
    # swap-pop moves the unvisited tail into the current position
    assert entry is not None and entry[2] == names[-1]
    band, index, _ = entry
    cursor.advance(band, index, True)
    for name in names[MAX_WALK + 1 :]:
        if name == names[-1]:
            continue
        entry = cursor.next_member(synthetic_index)
        assert entry is not None and entry[2] == name
        band, index, _ = entry
        cursor.advance(band, index, True)
    assert cursor.next_member(synthetic_index) is None
    entry = cursor.next_member(synthetic_index)
    assert entry is not None and entry[2] == names[0]
    tests += 1

    # Three-member migration regression: [alpha, gamma, beta] removes alpha,
    # swap-pops beta into index zero, and exposes alpha's refreshed higher band
    # during the same walk without losing the current-index replacement.
    migration_index = RedemptionBucketIndex()
    for name in ("alpha", "gamma", "beta"):
        migration_index.sync(name, Fraction(100), 100)
    migration_cursor = PersistentOuterCursor()
    entry = migration_cursor.next_member(migration_index)
    assert entry is not None and entry == (100, 0, "alpha")
    old_band, old_index, _ = entry
    migration_index.sync("alpha", Fraction(500), 100)
    migration_cursor.advance(
        old_band, old_index, migration_index.is_at("alpha", old_band, old_index)
    )
    assert migration_index.members[100] == ["beta", "gamma"]
    assert migration_index.member_band["alpha"] == 500
    assert migration_index.next_bucket(101) == 500
    assert migration_cursor.next_member(migration_index) == (100, 0, "beta")
    migration_cursor.advance(100, 0, True)
    assert migration_cursor.next_member(migration_index) == (100, 1, "gamma")
    migration_cursor.advance(100, 1, True)
    # Literal Engine parity: once the old band is exhausted, the immediately
    # refreshed higher bucket can return alpha again in this external walk.
    assert migration_cursor.next_member(migration_index) == (500, 0, "alpha")
    tests += 1

    # Vault observation is one aggregate funded-atoms / historical-AUM-seconds
    # ratio across children, independent of their current exposure weights.
    aggregate_world = World(scenario, BASE_SHOCK_STEP, 6, 14, 7, "auto_12h")
    alpha0 = aggregate_world.venues["alpha-0"]
    alpha1 = aggregate_world.venues["alpha-1"]
    alpha0.funded_history = [10]
    alpha0.exposure_history = [100]
    alpha0.last_positive_claim = 0
    alpha0.exposure = 1_000_000
    alpha1.funded_history = [10]
    alpha1.exposure_history = [300]
    alpha1.last_positive_claim = 0
    alpha1.exposure = 1
    expected_aggregate = Fraction(20 * YEAR * BPS, 400 * STEP_SECONDS)
    assert aggregate_world.rates(0)["alpha"] == expected_aggregate
    tests += 1

    # Target phi raises the mutable declared obligation. Auto mode expires only
    # the rank override after 12h; the raised obligation remains. A later lower
    # avoidance snapshot cannot qualify or lower sticky rank without a curator
    # declaration action (none is modeled).
    phi_raw = {name: Fraction(100) for name in VAULT_BY_NAME}
    auto_phi = World(scenario, BASE_SHOCK_STEP, 6, 14, 7, "auto_12h")
    auto_phi.current_declared_rate["alpha"] = Fraction(100)
    assert auto_phi.qualifies_phi("alpha", 500, 100, Fraction(500))
    auto_phi._record_phi("alpha", Fraction(500), BASE_SHOCK_STEP)
    assert auto_phi.rank_rates(phi_raw, BASE_SHOCK_STEP)["alpha"] == 500
    assert auto_phi.rank_rates(phi_raw, BASE_SHOCK_STEP + 1)["alpha"] == 100
    assert auto_phi.current_declared_rate["alpha"] == 500
    assert not auto_phi.qualifies_phi("alpha", 500, 100, Fraction(300))
    sticky_phi = World(scenario, BASE_SHOCK_STEP, 6, 14, 7, "sticky")
    sticky_phi.current_declared_rate["alpha"] = Fraction(100)
    sticky_phi._record_phi("alpha", Fraction(500), BASE_SHOCK_STEP)
    assert sticky_phi.rank_rates(phi_raw, BASE_SHOCK_STEP + 100)["alpha"] == 500
    assert not sticky_phi.qualifies_phi("alpha", 500, 100, Fraction(300))
    assert sticky_phi.current_declared_rate["alpha"] == 500
    assert sticky_phi.rank_rates(phi_raw, BASE_SHOCK_STEP + 100)["alpha"] == 500
    tests += 1

    # pairedScale conversion refunds the exact sub-native canonical remainder.
    for paired_decimals in range(19):
        paired_scale = 10 ** (18 - paired_decimals)
        for canonical in (0, 1, paired_scale - 1, paired_scale, paired_scale + 1, 10**18 + 17):
            native, remainder = canonical_to_native(canonical, paired_decimals)
            assert canonical == native * paired_scale + remainder
            assert 0 <= remainder < paired_scale
    tests += 1

    # Monetary results remain native-decimal stable to sub-dollar rounding.
    sample = next(s for s in SCENARIOS if s.name == "temporary_dip")
    six = simulate_case(sample, 0, 14, 7, 6, "auto_12h")
    eighteen = simulate_case(sample, 0, 14, 7, 18, "auto_12h")
    for metric in ("demand_usd", "misallocated_usd", "unserved_usd"):
        assert abs(Fraction(six[metric]) - Fraction(eighteen[metric])) <= 1
    tests += 1

    first_rows = build_rows()
    first = csv_bytes(first_rows)
    assert first == csv_bytes(first_rows)
    representative = simulate_case(sample, 3, 28, 14, 6, "sticky")
    assert representative == simulate_case(sample, 3, 28, 14, 6, "sticky")
    _CACHED_ROWS = first_rows
    tests += 1
    return tests


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output", type=Path,
        default=Path("tools/simulations/results/observed_rate_outcomes.csv"),
    )
    parser.add_argument("--self-test-only", action="store_true")
    args = parser.parse_args()
    passed = run_self_tests()
    print(f"self-tests: {passed}/{passed} passed")
    if args.self_test_only:
        return
    rows = _CACHED_ROWS if _CACHED_ROWS is not None else build_rows()
    payload = csv_bytes(rows)
    digest = hashlib.sha256(payload).hexdigest()
    # The digest is printed rather than embedded in the payload, avoiding a
    # self-referential checksum. The decision rows describe the selection.
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"rows: {len(rows)} total")
    print(f"output: {args.output}")
    print(f"sha256: {digest}")


if __name__ == "__main__":
    main()
