"""Exact-integer acceptance oracle; enumerates owners, with no on-chain bound.

Snapshots and cumulative receipt totals are authenticated inputs by assumption.
Cash is an abstract physical bucket, not evidence of token custody. Lifetime
allocation cursors are never balances and never another physical claim.
"""
from dataclasses import dataclass, replace


def require(condition, message):
    if not condition:
        raise ValueError(message)


def natural(value):
    require(type(value) is int and value >= 0, 'expected nonnegative exact integer')
    return value


def name(value):
    require(isinstance(value, str) and bool(value), 'expected nonempty identifier')
    return value


def checked_pairs(pairs):
    require(type(pairs) is tuple, 'pairs must be immutable tuples')
    owners = set()
    for pair in pairs:
        require(type(pair) is tuple and len(pair) == 2, 'invalid owner pair')
        owner, amount = pair
        name(owner)
        natural(amount)
        require(owner not in owners, 'duplicate owner')
        owners.add(owner)
    return pairs


def pairs(mapping):
    return checked_pairs(tuple(mapping.items()))


@dataclass(frozen=True)
class LossLot:
    lot_id: str
    weights: tuple
    funded: int
    allocated: tuple  # Lifetime cursor q_i(F); independent of surviving live claims.

    def __post_init__(self):
        name(self.lot_id)
        checked_pairs(self.weights)
        require(bool(self.weights) and all(w > 0 for _, w in self.weights), 'empty/zero ownership')
        natural(self.funded)
        checked_pairs(self.allocated)
        require(self.allocated == self.targets(self.funded), 'invalid lifetime allocation cursor')

    @classmethod
    def empty(cls, lot_id, weights):
        weights = pairs(weights)
        return cls(lot_id, weights, 0, tuple((owner, 0) for owner, _ in weights))

    def targets(self, funded):
        natural(funded)
        total = sum(weight for _, weight in self.weights)
        return tuple((owner, funded * weight // total) for owner, weight in self.weights)

    @property
    def reserved(self):
        return self.funded - sum(value for _, value in self.allocated)


@dataclass(frozen=True)
class State:
    live: tuple
    lots: tuple
    cash: int
    revision: int = 0

    def __post_init__(self):
        checked_pairs(self.live)
        require(type(self.lots) is tuple and all(isinstance(lot, LossLot) for lot in self.lots), 'invalid lots')
        require(len({lot.lot_id for lot in self.lots}) == len(self.lots), 'duplicate source lot')
        natural(self.cash)
        natural(self.revision)
        require(self.cash == sum(value for _, value in self.live) + sum(lot.reserved for lot in self.lots),
                'cash != live owner claims + isolated lot reserves')

    @classmethod
    def start(cls, live, historical_losses):
        """Start after authenticated historical losses/refills, not recreate their custody."""
        live = pairs(live)
        lots = tuple(LossLot.empty(lot_id, weights) for lot_id, weights in historical_losses.items())
        return cls(live, lots, sum(value for _, value in live))

    def lot(self, lot_id):
        for lot in self.lots:
            if lot.lot_id == lot_id:
                return lot
        raise ValueError('unknown source lot')


@dataclass(frozen=True)
class FundingTransition:
    before: State
    lot_id: str
    cumulative_funded: int
    credit: tuple
    reserve_before: int
    reserve_after: int
    after: State


def expected_funding(state, lot_id, cumulative_funded):
    """Pure preview: receipt, pointwise credit and reserve change compose atomically."""
    lot = state.lot(lot_id)
    natural(cumulative_funded)
    require(cumulative_funded >= lot.funded, 'decreasing cumulative funding')
    target = lot.targets(cumulative_funded)
    credit = tuple((owner, new - old) for (owner, new), (_, old) in zip(target, lot.allocated))
    updated = replace(lot, funded=cumulative_funded, allocated=target)
    live = dict(state.live)
    for owner, amount in credit:
        live[owner] = live.get(owner, 0) + amount
    receipt = cumulative_funded - lot.funded
    require(sum(value for _, value in credit) + updated.reserved - lot.reserved == receipt,
            'funding transition does not conserve')
    after = State(pairs(live), tuple(updated if item.lot_id == lot_id else item for item in state.lots),
                  state.cash + receipt, state.revision + 1)
    return FundingTransition(state, lot_id, cumulative_funded, credit, lot.reserved, updated.reserved, after)


def commit_funding(current, transition):
    """Reject stale or fabricated proposals; pure reevaluation alone credits nothing."""
    require(current == transition.before, 'stale prestate')
    require(transition == expected_funding(current, transition.lot_id, transition.cumulative_funded),
            'invalid pointwise transition')
    return transition.after


def validate_observed(transition, live, cash, reserves):
    """Compare live owners, cash and reserves only, not persisted allocation cursors.

    Passing this scoped observation check does not establish implementation cursor
    correctness. Full modeled poststate/cursor validation belongs to commit_funding.
    """
    observed = dict(pairs(live))
    natural(cash)
    observed_reserves = dict(pairs(reserves))
    require(observed == dict(transition.after.live), 'pointwise live balances differ')
    require(cash == transition.after.cash, 'physical receipt differs')
    require(observed_reserves == {lot.lot_id: lot.reserved for lot in transition.after.lots},
            'source-lot reserves differ')


def spend_live(state, owner, amount):
    """Abstract outflow only; grants no withdrawal eligibility or timing policy."""
    natural(amount)
    live = dict(state.live)
    require(amount <= live.get(owner, 0), 'cannot spend reserve or another owner claim')
    live[owner] = live.get(owner, 0) - amount
    return State(pairs(live), state.lots, state.cash - amount, state.revision + 1)


def apply_exact_loss(state, new_lot_id, supplied_loss):
    """Accept only supplied exactly proportional/divisible fixtures; choose no rounding."""
    name(new_lot_id)
    require(all(lot.lot_id != new_lot_id for lot in state.lots), 'duplicate source lot')
    losses = dict(pairs(supplied_loss))
    live = dict(state.live)
    total_live = sum(live.values())
    total_loss = sum(losses.values())
    require(0 < total_loss <= total_live, 'invalid exact loss amount')
    for owner in live.keys() | losses.keys():
        balance, loss = live.get(owner, 0), losses.get(owner, 0)
        require(loss <= balance and loss * total_live == total_loss * balance,
                'loss vector is not exactly proportional/divisible')
    remaining = {owner: balance - losses.get(owner, 0) for owner, balance in live.items()}
    new_lot = LossLot.empty(new_lot_id, {owner: loss for owner, loss in losses.items() if loss})
    return State(pairs(remaining), state.lots + (new_lot,), state.cash - total_loss, state.revision + 1)
