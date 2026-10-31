"""Independent reference comparisons and adversarial complete-witness controls."""
import argparse
from dataclasses import replace
from functools import reduce
import hashlib
import importlib.util
from math import gcd
from pathlib import Path
import random
import sys
import unittest

sys.dont_write_bytecode = True
import carry_bridge_composite_commitments as c

parser = argparse.ArgumentParser()
parser.add_argument('--reference', required=True, type=Path)
args, remaining = parser.parse_known_args()
# Bind the independent acceptance oracle to an explicit pinned file, never edit it.
REFERENCE_SHA256 = '2181f0e19e78935254b742f64ad2116f6e73f5f0dfe1d5866c3098f249621fbc'
reference_bytes = args.reference.read_bytes()
if hashlib.sha256(reference_bytes).hexdigest() != REFERENCE_SHA256:
    raise SystemExit('reference oracle hash differs from pinned acceptance source')
spec = importlib.util.spec_from_file_location('independent_recovery_reference', args.reference)
r = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = r
spec.loader.exec_module(r)
sys.argv = [sys.argv[0]] + remaining

DOMAIN = c.Domain(101, 202, 1)


def ref_pairs(owners):
    return {str(o): n for o, n in owners}


class Harness:
    def __init__(self, live, historical=None):
        historical = historical or {}
        self.snapshots = {name: c.positive_pairs(weights) for name, weights in historical.items()}
        lots = tuple(c.Lot(name, c.owner_root(weights), sum(n for _, n in weights),
                           sum(n for _, n in weights))
                     for name, weights in sorted(self.snapshots.items()))
        self.state = c.State(DOMAIN, c.positive_pairs(live), lots, sum(live.values()))
        self.reference = r.State.start(ref_pairs(self.state.live),
                                       {n: ref_pairs(w) for n, w in self.snapshots.items()})

    def apply(self, operation):
        before = self.state
        funding = type(operation) is c.Funding
        snapshot = self.snapshots[operation.lot_id] if funding else ()
        witness = c.Witness(before, snapshot)
        receipt = operation.cumulative_funded - before.lot(operation.lot_id).funded if funding else None
        proposed = c.expected_post(witness, operation, expected_receipt=receipt)
        self.state = c.verify(before.root, witness, operation, proposed, expected_receipt=receipt)
        if funding:
            transition = r.expected_funding(self.reference, operation.lot_id, operation.cumulative_funded)
            self.reference = r.commit_funding(self.reference, transition)
        elif type(operation) is c.Spend:
            self.reference = r.spend_live(self.reference, str(operation.owner), operation.amount)
        elif type(operation) is c.ExactLoss:
            # Oracle stores actual debit weights; candidate reuses preloss balance weights.
            total = sum(n for _, n in self.reference.live)
            losses = {o: operation.amount * n // total for o, n in self.reference.live}
            self.reference = r.apply_exact_loss(self.reference, operation.lot_id, losses)
            self.snapshots[operation.lot_id] = before.live
        else:
            live = dict(self.reference.live)
            owner = str(operation.owner)
            live[owner] = live.get(owner, 0) + operation.amount
            self.reference = r.State(r.pairs(live), self.reference.lots,
                                     self.reference.cash + operation.amount, self.reference.revision + 1)
        self.compare()
        return self.state

    def compare(self):
        assert ref_pairs(self.state.live) == {o: n for o, n in self.reference.live if n}
        assert self.state.cash == self.reference.cash
        assert self.state.revision == self.reference.revision
        assert len(self.state.lots) == len(self.reference.lots)
        for item in self.state.lots:
            original = self.reference.lot(item.lot_id)
            assert item.funded == original.funded
            assert item.reserve == original.reserved
            weights = self.snapshots[item.lot_id]
            for funded in range(item.debit_ceiling + 1):
                targets = {str(o): funded * s // item.total for o, s in weights}
                assert targets == dict(original.targets(funded))


class Commitments(unittest.TestCase):
    def assert_live(self, harness, expected):
        self.assertEqual(dict(harness.state.live), expected)

    def test_sparse_tree_against_independent_single_leaf_construction(self):
        def framed(tag, *payload):
            encoded = [tag.encode('ascii'), *payload]
            raw = bytearray()
            for field in encoded:
                raw.extend(len(field).to_bytes(8, 'big'))
                raw.extend(field)
            return hashlib.sha256(raw).digest()
        for owner in (0, 1, 2**159, 2**160 - 1):
            leaf = framed('cs3.owner.leaf.v1', owner.to_bytes(20, 'big'), b'7')
            empty = framed('cs3.owner.empty.v1')
            cursor = owner
            for level in range(160):
                left, right = (empty, leaf) if cursor & 1 else (leaf, empty)
                leaf = framed('cs3.owner.node.v1', str(level).encode(), left, right)
                empty = framed('cs3.owner.node.v1', str(level).encode(), empty, empty)
                cursor >>= 1
            self.assertEqual(c.owner_root(((owner, 7),)), leaf)

    def test_historical_owner_and_repeated_loss_composition(self):
        h = Harness({2: 150}, {'old': {1: 100}})
        h.apply(c.Funding('old', 60))
        self.assert_live(h, {1: 60, 2: 150})
        pre = h.state
        h.apply(c.ExactLoss('new', 70))
        self.assert_live(h, {1: 40, 2: 100})
        self.assertEqual(h.state.lot('new').snapshot_root, pre.live_root)
        self.assertEqual((h.state.lot('new').total, h.state.lot('new').debit_ceiling), (210, 70))
        self.assertEqual(dict(h.reference.lot('new').weights), {'1': 20, '2': 50})
        h.apply(c.Funding('new', 70))
        self.assert_live(h, {1: 60, 2: 150})
        h.apply(c.ExactLoss('independent', 70))
        self.assertEqual(len(h.state.lots), 3)
        h.apply(c.Deposit(3, 70))
        h.apply(c.ExactLoss('third', 21))
        self.assert_live(h, {1: 36, 2: 90, 3: 63})

    def test_old_lot_late_funding_after_spend_and_new_loss(self):
        h = Harness({2: 150}, {'old': {1: 100}})
        steps = (
            (c.Funding('old', 60), {1: 60, 2: 150}, 210, 60, None),
            (c.Spend(1, 30), {1: 30, 2: 150}, 180, 60, None),
            (c.ExactLoss('new', 60), {1: 20, 2: 100}, 120, 60, 0),
            (c.Funding('old', 90), {1: 50, 2: 100}, 150, 90, 0),
            (c.Funding('new', 60), {1: 60, 2: 150}, 210, 90, 60),
        )
        for operation, live, cash, old_cursor, new_cursor in steps:
            with self.subTest(operation=operation):
                h.apply(operation)
                h.compare()
                self.assert_live(h, live)
                self.assertEqual(h.state.cash, cash)
                self.assertEqual(h.state.cash, sum(live.values()))
                self.assertEqual(h.state.lot('old').funded, old_cursor)
                if new_cursor is not None:
                    self.assertEqual(h.state.lot('new').funded, new_cursor)
                self.assertTrue(all(lot.reserve == 0 for lot in h.state.lots))
                self.assertEqual(h.state.cash,
                                 sum(amount for _, amount in h.state.live)
                                 + sum(lot.reserve for lot in h.state.lots))
                if type(operation) is c.ExactLoss:
                    self.assertEqual(dict(h.reference.lot('new').weights), {'1': 10, '2': 50})

    def test_same_funding_survives_loss_spend_and_total_depletion(self):
        h = Harness({2: 150}, {'old': {1: 100}})
        h.apply(c.Funding('old', 60))
        h.apply(c.ExactLoss('new', 70))
        for action in (None, c.Spend(1, 40), c.ExactLoss('empty', 100)):
            if action:
                h.apply(action)
            before = h.state
            h.apply(c.Funding('old', 60))
            self.assertEqual((h.state.live, h.state.cash, h.state.lots),
                             (before.live, before.cash, before.lots))
        self.assertEqual(h.state.live, ())
        self.assertEqual(h.state.lot('old').funded, 60)

    def test_cumulative_equal_owners_and_release_of_old_reserve(self):
        h = Harness({}, {'equal': {1: 1, 2: 1}})
        h.apply(c.Funding('equal', 1))
        self.assertEqual((h.state.live, h.state.lot('equal').reserve), ((), 1))
        h.apply(c.Funding('equal', 2))
        self.assert_live(h, {1: 1, 2: 1})
        h = Harness({}, {'three': {1: 1, 2: 1, 3: 1}})
        h.apply(c.Funding('three', 2))
        self.assertEqual(h.state.lot('three').reserve, 2)
        h.apply(c.Funding('three', 3))
        self.assert_live(h, {1: 1, 2: 1, 3: 1})
        self.assertEqual(h.state.cash, 3)

    def test_terminal_dust_isolated_from_other_lots_and_spend(self):
        h = Harness({1: 3}, {})
        h.apply(c.Deposit(2, 3))
        h.apply(c.ExactLoss('dust', 2))  # preloss weights 3:3; D=2
        # Explicit historical fixture with D below S and nondivisible recovery targets.
        lot = c.Lot('terminal', c.owner_root(((1, 2), (2, 1))), 3, 1)
        h = Harness({}, {'other': {3: 1, 4: 1}})
        h.snapshots['terminal'] = ((1, 2), (2, 1))
        h.state = replace(h.state, lots=h.state.lots + (lot,))
        h.reference = replace(h.reference, lots=h.reference.lots + (r.LossLot.empty('terminal', {'1': 2, '2': 1}),))
        h.apply(c.Funding('terminal', 1))
        h.apply(c.Funding('other', 2))
        self.assertEqual(h.state.lot('terminal').reserve, 1)
        with self.assertRaises(ValueError):
            c.expected_post(c.Witness(h.state), c.Spend(1, 1))
        with self.assertRaises(ValueError):
            c.expected_post(c.Witness(h.state, h.snapshots['terminal']), c.Funding('terminal', 2), expected_receipt=1)

    def test_complete_poststate_negative_controls(self):
        h = Harness({2: 150}, {'old': {1: 100}})
        w, op = c.Witness(h.state, h.snapshots['old']), c.Funding('old', 60)
        post = c.expected_post(w, op, expected_receipt=60)
        bad = [replace(post, live=((2, 210),)),
               replace(post, lots=w.before.lots),  # Mass balances even with reset cursor.
               replace(post, revision=post.revision - 1),
               replace(post, domain=c.Domain(101, 203, 1))]
        for proposed in bad:
            with self.subTest(proposed=proposed), self.assertRaises(ValueError):
                c.verify(h.state.root, w, op, proposed, expected_receipt=60)
        with self.assertRaises(ValueError):
            c.verify(post.root, w, op, post, expected_receipt=60)
        for receipt in (59, 61, True, -1):
            with self.subTest(receipt=receipt), self.assertRaises(ValueError):
                c.verify(h.state.root, w, op, post, expected_receipt=receipt)
        for fake_pre in (replace(h.state, live=((3, 150),)), replace(h.state, lots=())):
            with self.assertRaises(ValueError):
                c.verify(h.state.root, c.Witness(fake_pre, w.snapshot), op, post, expected_receipt=60)
        funded = Harness({}, {'old': {1: 100}})
        funded.apply(c.Funding('old', 60))
        for total in (59, 101):
            with self.assertRaises(ValueError):
                c.expected_post(c.Witness(funded.state, funded.snapshots['old']),
                                c.Funding('old', total), expected_receipt=max(0, total - 60))

    def test_reserve_movement_and_lot_merge_rejected(self):
        h = Harness({}, {'a': {1: 3, 2: 3, 3: 3}, 'b': {1: 3, 2: 3, 3: 3}})
        h.apply(c.Funding('a', 4))
        h.apply(c.Funding('b', 4))
        w, op = c.Witness(h.state), c.Deposit(4, 1)
        post = c.expected_post(w, op)
        a, b = post.lots
        moved = replace(post, lots=(replace(a, reserve=0), replace(b, reserve=2)))
        merged = replace(post, lots=(replace(a, reserve=2),))
        for proposed in (moved, merged):
            with self.assertRaises(ValueError):
                c.verify(w.before.root, w, op, proposed)

    def test_snapshot_root_total_domain_and_canonicality_controls(self):
        h = Harness({}, {'old': {1: 2, 2: 1}})
        op = c.Funding('old', 1)
        for snapshot in (((1, 2),), ((1, 1), (2, 2))):
            with self.assertRaises(ValueError):
                c.expected_post(c.Witness(h.state, snapshot), op, expected_receipt=1)
        bad_lot = replace(h.state.lot('old'), total=4)
        bad_state = replace(h.state, lots=(bad_lot,))
        with self.assertRaises(ValueError):
            c.expected_post(c.Witness(bad_state, h.snapshots['old']), op, expected_receipt=1)
        altered = replace(h.state, lots=(replace(h.state.lot('old'), snapshot_root=b'x' * 32),))
        with self.assertRaises(ValueError):
            c.verify(h.state.root, c.Witness(altered, h.snapshots['old']), op, h.state, expected_receipt=1)
        for domain in (c.Domain(102, 202, 1), c.Domain(101, 203, 1), c.Domain(101, 202, 2)):
            swapped = replace(h.state, domain=domain)
            self.assertNotEqual(swapped.root, h.state.root)
            with self.assertRaises(ValueError):
                c.verify(h.state.root, c.Witness(swapped), c.Deposit(1, 1), swapped)
        self.assertNotEqual(c.hash_parts('cs3.owner.empty.v1'), c.hash_parts('cs3.lots.v1'))
        for owners in (((1, 1), (1, 2)), ((2, 1), (1, 1)), ((True, 1),),
                       ((-1, 1),), ((2**160, 1),), ((1, True),), ((1, -1),), ((1, 0),)):
            with self.subTest(owners=owners), self.assertRaises(ValueError):
                c.owner_root(owners)

    def test_exact_loss_rejections_and_snapshot_immutability(self):
        h = Harness({1: 2, 2: 1})
        with self.assertRaisesRegex(ValueError, 'nonintegral'):
            c.expected_post(c.Witness(h.state), c.ExactLoss('bad', 1))
        h.apply(c.ExactLoss('good', 3))
        old = h.state.lot('good')
        h.apply(c.Deposit(3, 7))
        h.apply(c.Spend(3, 7))
        self.assertEqual(old, h.state.lot('good'))
        with self.assertRaises(ValueError):
            c.expected_post(c.Witness(h.state), c.ExactLoss('good', 1))

    def test_seeded_short_differential_sequences(self):
        for seed in range(12):
            rng = random.Random(seed)
            h = Harness({o: rng.randint(1, 5) * 6 for o in range(1, rng.randint(2, 5) + 1)})
            for step in range(20):
                live = dict(h.state.live)
                choices = ['deposit', 'spend', 'fund', 'loss']
                choice = rng.choice(choices)
                if choice == 'fund' and h.state.lots:
                    lot = rng.choice(h.state.lots)
                    op = c.Funding(lot.lot_id, rng.randint(lot.funded, lot.debit_ceiling))
                elif choice == 'spend' and live:
                    owner = rng.choice(list(live))
                    op = c.Spend(owner, rng.randint(0, live[owner]))
                elif choice == 'loss' and live and len(h.state.lots) < 3:
                    divisor = reduce(gcd, live.values())
                    total = sum(live.values())
                    op = c.ExactLoss('loss-%02d' % step, total // divisor * rng.randint(1, divisor))
                else:
                    op = c.Deposit(rng.randint(1, 5), rng.randint(1, 6))
                h.apply(op)


if __name__ == '__main__':
    unittest.main()
