"""Draft reference: complete owner/lot enumeration with sorting overhead.

SHA256 is a Python commitment candidate, not an adopted EVM hash scheme.
Synthetic owner claims are nontransferable. Abstract spend chooses no exit policy.
No custody or on-chain proof is supplied.
"""
from dataclasses import dataclass, replace
import hashlib


def require(ok, message):
    if not ok:
        raise ValueError(message)


def natural(value):
    require(type(value) is int and value >= 0, 'expected nonnegative exact integer')
    return value


def address(value):
    natural(value)
    require(value < 2**160, 'address exceeds 160 bits')
    return value


def identifier(value):
    require(type(value) is str and bool(value), 'expected nonempty identifier')
    value.encode('utf8')
    return value


def digest(value):
    require(type(value) is bytes and len(value) == 32, 'expected 32-byte digest')
    return value


def uint(value):
    natural(value)
    return str(value).encode('ascii')


def hash_parts(domain, *parts):
    """Length-framed domain and payloads; no concatenation ambiguity claimed away."""
    fields = (domain.encode('ascii'),) + parts
    require(all(type(p) is bytes for p in fields), 'hash fields must be bytes')
    return hashlib.sha256(b''.join(len(p).to_bytes(8, 'big') + p for p in fields)).digest()


def owner_pairs(value):
    """Complete positive owner map, canonical address order, immutable tuple."""
    require(type(value) is tuple, 'owner map must be a tuple')
    last = -1
    for pair in value:
        require(type(pair) is tuple and len(pair) == 2, 'malformed owner pair')
        owner, amount = pair
        address(owner)
        natural(amount)
        require(owner > last, 'duplicate or noncanonical owners')
        require(amount > 0, 'zero owner entries are noncanonical')
        last = owner
    return value


def positive_pairs(mapping):
    return owner_pairs(tuple(sorted((o, n) for o, n in mapping.items() if n)))


def owner_root(owners):
    """Sparse tree with exactly 160 address bits; omits default-only branches."""
    owner_pairs(owners)
    nodes = {o: hash_parts('cs3.owner.leaf.v1', o.to_bytes(20, 'big'), uint(n))
             for o, n in owners}
    empty = hash_parts('cs3.owner.empty.v1')
    for level in range(160):
        parents = {i >> 1 for i in nodes}
        nodes = {p: hash_parts('cs3.owner.node.v1', uint(level),
                              nodes.get(p * 2, empty), nodes.get(p * 2 + 1, empty))
                 for p in parents}
        empty = hash_parts('cs3.owner.node.v1', uint(level), empty, empty)
    return nodes.get(0, empty)


@dataclass(frozen=True)
class Domain:
    vault: int
    asset: int
    chain: int
    schema_version: int = 1

    def __post_init__(self):
        address(self.vault)
        address(self.asset)
        natural(self.chain)
        natural(self.schema_version)
        require(self.schema_version == 1, 'unsupported schema')

    def commitment(self):
        return hash_parts('cs3.domain.v1', self.vault.to_bytes(20, 'big'),
                          self.asset.to_bytes(20, 'big'), uint(self.chain), uint(self.schema_version))


@dataclass(frozen=True)
class Lot:
    lot_id: str
    snapshot_root: bytes
    total: int
    debit_ceiling: int
    funded: int = 0  # Lifetime cursor; never inferred from surviving live balances.
    reserve: int = 0

    def __post_init__(self):
        identifier(self.lot_id)
        digest(self.snapshot_root)
        for n in (self.total, self.debit_ceiling, self.funded, self.reserve):
            natural(n)
        require(0 < self.debit_ceiling <= self.total, 'invalid authenticated debit ceiling')
        require(self.funded <= self.debit_ceiling, 'funding exceeds debit ceiling')
        require(self.reserve <= self.funded, 'invalid reserve')

    def commitment(self):
        return hash_parts('cs3.lot.v1', self.lot_id.encode('utf8'), self.snapshot_root,
                          uint(self.total), uint(self.debit_ceiling), uint(self.funded), uint(self.reserve))


@dataclass(frozen=True)
class State:
    domain: Domain
    live: tuple
    lots: tuple
    cash: int
    revision: int = 0

    def __post_init__(self):
        require(type(self.domain) is Domain, 'invalid domain')
        owner_pairs(self.live)
        require(type(self.lots) is tuple and all(type(x) is Lot for x in self.lots), 'invalid lots')
        ids = tuple(x.lot_id for x in self.lots)
        require(ids == tuple(sorted(set(ids))), 'duplicate or noncanonical lots')
        natural(self.cash)
        natural(self.revision)
        require(self.cash == sum(n for _, n in self.live) + sum(x.reserve for x in self.lots),
                'cash != live + isolated reserves')

    @property
    def live_root(self):
        return owner_root(self.live)

    @property
    def root(self):
        return hash_parts('cs3.state.v1', self.domain.commitment(), uint(self.revision),
                          uint(self.cash), self.live_root,
                          hash_parts('cs3.lots.v1', *(x.commitment() for x in self.lots)))

    def lot(self, lot_id):
        identifier(lot_id)
        for item in self.lots:
            if item.lot_id == lot_id:
                return item
        raise ValueError('unknown lot')


@dataclass(frozen=True)
class Witness:
    before: State  # Full current map + ALL lot descriptors, not a membership proof.
    snapshot: tuple = ()  # Complete immutable target snapshot for funding only.

    def __post_init__(self):
        require(type(self.before) is State, 'invalid prestate')
        owner_pairs(self.snapshot)


@dataclass(frozen=True)
class Deposit:
    owner: int
    amount: int


@dataclass(frozen=True)
class Spend:
    owner: int
    amount: int


@dataclass(frozen=True)
class ExactLoss:
    lot_id: str
    amount: int


@dataclass(frozen=True)
class Funding:
    lot_id: str
    cumulative_funded: int


def expected_post(witness, operation, *, expected_receipt=None):
    """Trusted caller supplies operation and independently observed receipt amount.

    A receipt amount is a prerequisite, NOT token/custody authentication here.
    ExactLoss is restricted to divisible proportional fixtures; no rounding policy.
    """
    require(type(witness) is Witness, 'complete witness required')
    before = witness.before
    live, lots, cash = dict(before.live), before.lots, before.cash
    if type(operation) is Funding:
        lot = before.lot(operation.lot_id)
        funded = natural(operation.cumulative_funded)
        require(lot.funded <= funded <= lot.debit_ceiling, 'funding outside lifetime bounds')
        natural(expected_receipt)
        require(expected_receipt == funded - lot.funded, 'external receipt differs')
        weights = witness.snapshot
        require(owner_root(weights) == lot.snapshot_root, 'snapshot root differs')
        require(sum(s for _, s in weights) == lot.total, 'snapshot total differs')
        old = tuple((o, lot.funded * s // lot.total) for o, s in weights)
        new = tuple((o, funded * s // lot.total) for o, s in weights)
        require(lot.reserve == lot.funded - sum(n for _, n in old), 'prestate reserve differs')
        for (owner, target), (_, prior) in zip(new, old):
            live[owner] = live.get(owner, 0) + target - prior
        updated = replace(lot, funded=funded, reserve=funded - sum(n for _, n in new))
        lots = tuple(updated if x.lot_id == lot.lot_id else x for x in lots)
        cash += expected_receipt
    else:
        require(expected_receipt is None, 'receipt only applies to funding')
        require(not witness.snapshot, 'extraneous snapshot')
        if type(operation) in (Deposit, Spend):
            owner, amount = address(operation.owner), natural(operation.amount)
            if type(operation) is Spend:
                require(amount <= live.get(owner, 0), 'cannot spend reserve/other claims')
                amount = -amount
            live[owner] = live.get(owner, 0) + amount
            cash += amount
        elif type(operation) is ExactLoss:
            lot_id, loss = identifier(operation.lot_id), natural(operation.amount)
            require(all(x.lot_id != lot_id for x in lots), 'duplicate lot ID')
            total = sum(live.values())
            require(0 < loss <= total, 'invalid loss')
            require(all(loss * n % total == 0 for n in live.values()),
                    'nonintegral proportional loss is out of scope')
            lots = tuple(sorted(lots + (Lot(lot_id, before.live_root, total, loss),),
                                key=lambda x: x.lot_id))
            live = {o: n - loss * n // total for o, n in live.items()}
            cash -= loss
        else:
            raise ValueError('unsupported operation')
    return State(before.domain, positive_pairs(live), lots, cash, before.revision + 1)


def verify(expected_pre_root, witness, operation, proposed_post, *, expected_receipt=None):
    """Verify against trusted stored root; compare whole poststate, including cursors.

    Root alone supplies neither lookup nor witness availability. This enumerates
    current owners, target snapshot owners and all lots, with canonical sorting
    overhead; no succinct proof, prover or bounded verifier exists.
    """
    digest(expected_pre_root)
    require(type(witness) is Witness and witness.before.root == expected_pre_root,
            'stale or unauthenticated pre-root')
    require(type(proposed_post) is State, 'complete poststate required')
    expected = expected_post(witness, operation, expected_receipt=expected_receipt)
    require(proposed_post == expected, 'pointwise/full poststate differs')
    return expected
