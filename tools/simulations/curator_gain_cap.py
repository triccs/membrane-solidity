#!/usr/bin/env python3
"""Deterministic simulation of CuratorVault gain-cap accounting.

All amounts are integer token atoms.  The model deliberately separates claim
recognition from claim payment so partial venue liquidity cannot forgive a fee.
"""

from __future__ import annotations

from dataclasses import dataclass
from random import Random

WAD = 10**18
YEAR = 365 * 24 * 60 * 60
APR_DENOMINATOR = WAD * YEAR
BAND_WIDTH = 10**15  # 0.1 percentage point
MAX_BAND = 10_000
TREE_LEAVES = 16_384
DISCOVERY_BPS = 900
BPS = 10_000
MIN_INDEXED_AUM = 5 * WAD


@dataclass
class Ledger:
    last_settled_assets: int
    owed_protocol: int = 0
    owed_curator: int = 0
    recognized_protocol: int = 0
    recognized_curator: int = 0
    paid_protocol: int = 0
    paid_curator: int = 0
    curator_loss_absorbed: int = 0

    def visible_assets(self, gross_assets: int) -> int:
        return max(gross_assets - self.owed_protocol - self.owed_curator, 0)

    def settle(self, gross_assets: int, allowance: int, curator_fee_wad: int, liquidity: int):
        after_protocol = max(gross_assets - self.owed_protocol, 0)
        supported_curator_claim = max(after_protocol - self.last_settled_assets, 0)
        if self.owed_curator > supported_curator_claim:
            absorbed = self.owed_curator - supported_curator_claim
            self.owed_curator = supported_curator_claim
            self.curator_loss_absorbed += absorbed

        before = self.visible_assets(gross_assets)
        gain = max(before - self.last_settled_assets, 0)
        protocol_current = min(allowance, gain)
        curator_current = min(gain * curator_fee_wad // WAD, gain - protocol_current)
        user = gain - protocol_current - curator_current

        protocol_due = self.owed_protocol + protocol_current
        curator_due = self.owed_curator + curator_current
        protocol_paid = min(protocol_due, liquidity)
        liquidity -= protocol_paid
        protocol_owed = protocol_due - protocol_paid
        curator_paid = min(curator_due, liquidity) if protocol_owed == 0 else 0
        curator_owed = curator_due - curator_paid

        self.recognized_protocol += protocol_current
        self.recognized_curator += curator_current
        self.paid_protocol += protocol_paid
        self.paid_curator += curator_paid
        self.owed_protocol = protocol_owed
        self.owed_curator = curator_owed

        # Paid assets leave gross; unpaid claims become arrears. Both treatments
        # remove exactly the recognized claim from redemption-visible NAV.
        gross_after = gross_assets - protocol_paid - curator_paid
        after = self.visible_assets(gross_after)
        if gain:
            self.last_settled_assets = after

        assert protocol_current + curator_current + user == gain
        assert protocol_current + curator_current <= gain
        assert self.paid_protocol + self.owed_protocol == self.recognized_protocol
        assert self.paid_curator + self.owed_curator + self.curator_loss_absorbed == self.recognized_curator
        assert protocol_owed == 0 or curator_paid == 0
        assert after == before - protocol_current - curator_current
        return gross_after, gain, protocol_current, curator_current, user


def rounding_sweep() -> tuple[int, int]:
    """Return worst floor drift with and without a numerator remainder."""
    rng = Random(0xC0FFEE)
    worst_floor = 0
    worst_remainder = 0
    for _ in range(10_000):
        count = rng.randint(1, 64)
        gains = [rng.randrange(0, 10**12) for _ in range(count)]
        fee = rng.randrange(0, WAD + 1)
        aggregate = sum(gains) * fee // WAD
        micro = sum(g * fee // WAD for g in gains)
        worst_floor = max(worst_floor, aggregate - micro)
        assert 0 <= aggregate - micro <= count - 1

        remainder = 0
        carried = 0
        for gain in gains:
            numerator = gain * fee + remainder
            carried += numerator // WAD
            remainder = numerator % WAD
        worst_remainder = max(worst_remainder, aggregate - carried)
        assert carried == aggregate
    return worst_floor, worst_remainder


def apr_partition_sweep() -> tuple[int, int]:
    """Compare arbitrary time partitions with one equal-duration checkpoint."""
    rng = Random(0xA11CE)
    worst_allowance_drift = 0
    worst_remainder_drift = 0
    for _ in range(10_000):
        rate = rng.randrange(0, 5 * WAD)
        aum = rng.randrange(0, 10**30)
        spans = [rng.randrange(0, 10 * YEAR + 1) for _ in range(rng.randint(1, 40))]
        q, r = divmod(rate * aum, APR_DENOMINATOR)
        partition_allowance = 0
        partition_remainder = 0
        for dt in spans:
            partition_allowance += q * dt
            fractional = r * dt + partition_remainder
            add, partition_remainder = divmod(fractional, APR_DENOMINATOR)
            partition_allowance += add
        aggregate_allowance, aggregate_remainder = divmod(rate * aum * sum(spans), APR_DENOMINATOR)
        worst_allowance_drift = max(worst_allowance_drift, abs(partition_allowance - aggregate_allowance))
        worst_remainder_drift = max(worst_remainder_drift, abs(partition_remainder - aggregate_remainder))
        assert partition_allowance == aggregate_allowance
        assert partition_remainder == aggregate_remainder
    return worst_allowance_drift, worst_remainder_drift


def observed_rate(exposure: int, rate_exposure: int, funded: int) -> int:
    """Payment-backed APR, capped at the accrued effective-rate obligation."""
    if exposure == 0:
        return 0
    raw = funded * YEAR * WAD // exposure
    cap = rate_exposure // exposure
    return min(raw, cap)


def observed_rate_partition_sweep() -> tuple[int, int]:
    """Prove checkpoint and payment fragmentation cannot improve rank."""
    rng = Random(0x0B5E7EED)
    worst_rate_drift = 0
    worst_band_drift = 0
    for _ in range(10_000):
        rate = rng.randrange(0, 10 * WAD + 1)
        aum = rng.randrange(MIN_INDEXED_AUM, 10**30)
        spans = [rng.randrange(0, 10 * YEAR + 1) for _ in range(rng.randint(1, 64))]
        elapsed = sum(spans)
        exposure = sum(aum * dt for dt in spans)
        rate_exposure = sum(rate * aum * dt for dt in spans)
        assert exposure == aum * elapsed
        assert rate_exposure == rate * aum * elapsed

        funded, _ = divmod(rate * aum * elapsed, APR_DENOMINATOR)
        aggregate = observed_rate(aum * elapsed, rate * aum * elapsed, funded)
        partitioned = observed_rate(exposure, rate_exposure, funded)
        assert partitioned == aggregate

        # Splitting one authenticated payment cannot change the cumulative
        # numerator. Same-timestamp fragments are accumulated before division.
        remaining = funded
        fragments = []
        for _ in range(rng.randint(1, 64) - 1):
            part = rng.randrange(0, remaining + 1)
            fragments.append(part)
            remaining -= part
        fragments.append(remaining)
        fragmented = observed_rate(exposure, rate_exposure, sum(fragments))
        assert fragmented == aggregate

        worst_rate_drift = max(worst_rate_drift, rate - aggregate)
        worst_band_drift = max(
            worst_band_drift,
            rate // BAND_WIDTH - aggregate // BAND_WIDTH,
        )
    return worst_rate_drift, worst_band_drift


class RateTree:
    """Reference model for the fixed packed Solidity segment-tree shape."""

    def __init__(self) -> None:
        self.aum = [0] * (2 * TREE_LEAVES)
        self.weighted = [0] * (2 * TREE_LEAVES)

    def add(self, band: int, delta: int) -> None:
        assert 0 <= band <= MAX_BAND
        pos = TREE_LEAVES + band
        self.aum[pos] += delta
        self.weighted[pos] += band * delta
        assert self.aum[pos] >= 0
        pos //= 2
        while pos:
            self.aum[pos] = self.aum[2 * pos] + self.aum[2 * pos + 1]
            self.weighted[pos] = self.weighted[2 * pos] + self.weighted[2 * pos + 1]
            pos //= 2

    def avoidance_rate(self) -> int:
        target = self.aum[1] * DISCOVERY_BPS // BPS
        if target == 0:
            return 0
        remaining = target
        weighted = 0
        node = 1
        while node < TREE_LEAVES:
            left = 2 * node
            if remaining <= self.aum[left]:
                node = left
            else:
                weighted += self.weighted[left]
                remaining -= self.aum[left]
                node = left + 1
        band = node - TREE_LEAVES
        weighted += band * remaining
        return weighted * BAND_WIDTH // target


def rate_tree_sweep() -> None:
    """Compare bounded-tree discovery with a direct cheapest-depth scan."""
    rng = Random(0x5E6A)
    tree = RateTree()
    by_band = [0] * (MAX_BAND + 1)
    vaults: dict[int, tuple[int, int]] = {}
    for step in range(5_000):
        vault = rng.randrange(0, 1_000)
        old_band, old_aum = vaults.get(vault, (0, 0))
        if old_aum:
            tree.add(old_band, -old_aum)
            by_band[old_band] -= old_aum

        exact_aum = rng.randrange(0, 10_000 * WAD)
        rate = rng.randrange(0, 12 * WAD)
        indexed_aum = exact_aum if exact_aum >= MIN_INDEXED_AUM else 0
        band = min(rate // BAND_WIDTH, MAX_BAND)
        vaults[vault] = (band, indexed_aum)
        if indexed_aum:
            tree.add(band, indexed_aum)
            by_band[band] += indexed_aum

        if step % 25:
            continue
        total = sum(by_band)
        target = total * DISCOVERY_BPS // BPS
        if target == 0:
            expected = 0
        else:
            remaining = target
            weighted = 0
            for index, amount in enumerate(by_band):
                take = min(remaining, amount)
                weighted += index * take
                remaining -= take
                if remaining == 0:
                    break
            expected = weighted * BAND_WIDTH // target
        assert tree.aum[1] == total
        assert tree.avoidance_rate() == expected


def scenarios() -> None:
    unit = 10**6  # a six-decimal asset
    ledger = Ledger(last_settled_assets=1_000 * unit)

    # 100 gain, 60 protocol, 80%-of-gain curator quote capped to 40.
    gross, gain, p, c, user = ledger.settle(1_100 * unit, 60 * unit, 8 * 10**17, 25 * unit)
    assert (gain, p, c, user) == (100 * unit, 60 * unit, 40 * unit, 0)
    assert (ledger.owed_protocol, ledger.owed_curator) == (35 * unit, 40 * unit)
    assert ledger.visible_assets(gross) == 1_000 * unit

    # Curator receives nothing while any protocol amount remains due.
    gross, *_ = ledger.settle(gross, 0, 8 * 10**17, 34 * unit)
    assert (ledger.owed_protocol, ledger.owed_curator) == (unit, 40 * unit)
    assert ledger.paid_curator == 0

    # Once protocol is repaid in totality, residual liquidity reaches curator.
    gross, *_ = ledger.settle(gross, 0, 8 * 10**17, 41 * unit)
    assert (ledger.owed_protocol, ledger.owed_curator) == (0, 0)
    assert ledger.paid_protocol == 60 * unit
    assert ledger.paid_curator == 40 * unit

    # An unfunded curator fee remains first-loss: a gain reversal cancels the
    # contingent claim before it can collect from shareholder principal.
    lossy = Ledger(last_settled_assets=100 * unit)
    gross, *_ = lossy.settle(200 * unit, 0, 5 * 10**17, 0)
    assert lossy.owed_curator == 50 * unit
    gross, gain, _, curator, _ = lossy.settle(100 * unit, 0, 5 * 10**17, 100 * unit)
    assert (gain, curator, lossy.owed_curator, lossy.paid_curator) == (0, 0, 0, 0)
    assert lossy.curator_loss_absorbed == 50 * unit
    assert lossy.visible_assets(gross) == 100 * unit

    worst_floor, worst_remainder = rounding_sweep()
    apr_allowance_drift, apr_remainder_drift = apr_partition_sweep()
    observed_rate_drift, observed_band_drift = observed_rate_partition_sweep()
    rate_tree_sweep()
    print("gain-cap scenarios: PASS")
    print(f"floor-only worst sampled undershoot: {worst_floor} atoms")
    print(f"remainder-carry worst sampled undershoot: {worst_remainder} atoms")
    print("proven floor-only bound: at most settlements-1 atoms")
    print(f"APR partition allowance drift: {apr_allowance_drift} atoms")
    print(f"APR partition remainder drift: {apr_remainder_drift} numerator units")
    print(f"observed-rate partition drift: 0 (floor gap <= {observed_rate_drift} WAD units)")
    print(f"observed-rate maximum downward band gap: {observed_band_drift}")
    print("fixed-band segment-tree differential sweep: PASS")


if __name__ == "__main__":
    scenarios()
