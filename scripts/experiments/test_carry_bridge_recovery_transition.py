"""Reference-oracle checks only; not a Solidity mutation campaign."""
from dataclasses import FrozenInstanceError, replace
from itertools import product
import unittest

from carry_bridge_recovery_transition import (
    LossLot, State, apply_exact_loss, commit_funding, expected_funding,
    spend_live, validate_observed,
)


def fund(state, lot_id, target):
    return commit_funding(state, expected_funding(state, lot_id, target))


class RecoveryTransitionTests(unittest.TestCase):
    def fixture(self):
        # Historical A loss and subsequent B refill are authenticated prestate inputs.
        return State.start({'A': 0, 'B': 150}, {'old': {'A': 100}})

    def test_pointwise_wrong_current_owner_passes_mass_but_is_rejected(self):
        before = self.fixture()
        proposal = expected_funding(before, 'old', 60)
        wrong_live = {'A': 0, 'B': 210}
        self.assertEqual(sum(wrong_live.values()), proposal.after.cash)
        with self.assertRaisesRegex(ValueError, 'pointwise'):
            validate_observed(proposal, wrong_live, 210, {'old': 0})
        # Even an internally mass-balanced State cannot replace the pointwise result.
        wrong_after = replace(proposal.after, live=tuple(wrong_live.items()))
        with self.assertRaisesRegex(ValueError, 'invalid pointwise'):
            commit_funding(before, replace(proposal, after=wrong_after))
        with self.assertRaisesRegex(ValueError, 'invalid pointwise'):
            commit_funding(before, replace(proposal, credit=(('B', 60),)))
        validate_observed(proposal, {'A': 60, 'B': 150}, 210, {'old': 0})
        # Balance-only observation passes even if persistence resets the old cursor.
        reset_cursor_after = replace(proposal.after, lots=before.lots)
        validate_observed(proposal, dict(reset_cursor_after.live), reset_cursor_after.cash,
                          {lot.lot_id: lot.reserved for lot in reset_cursor_after.lots})
        with self.assertRaisesRegex(ValueError, 'invalid pointwise'):
            commit_funding(before, replace(proposal, after=reset_cursor_after))

    def test_r45_r46_replay_after_later_exact_loss(self):
        recovered = fund(self.fixture(), 'old', 60)
        self.assertEqual(dict(recovered.live), {'A': 60, 'B': 150})
        self.assertEqual(recovered.cash, 210)  # Old funded target is not another cash claim.
        after_loss = apply_exact_loss(recovered, 'later', {'A': 20, 'B': 50})
        self.assertEqual(dict(after_loss.live), {'A': 40, 'B': 100})
        self.assertEqual(dict(after_loss.lot('later').weights), {'A': 20, 'B': 50})
        self.assertEqual(dict(after_loss.lot('old').allocated), {'A': 60})
        self.assertEqual(recovered.cash - after_loss.cash, 70)
        self.assertEqual(sum(dict(recovered.live).values()) - sum(dict(after_loss.live).values()), 70)
        replay = expected_funding(after_loss, 'old', 60)
        self.assertEqual(dict(replay.credit), {'A': 0})
        unchanged = commit_funding(after_loss, replay)
        self.assertEqual(unchanged.live, after_loss.live)
        self.assertEqual(unchanged.cash, 140)
        # A new receipt on the old source credits only its lifetime increment.
        topup = expected_funding(unchanged, 'old', 70)
        self.assertEqual(dict(topup.credit), {'A': 10})
        self.assertEqual(topup.after.lot('later'), unchanged.lot('later'))
        # Funding the new loss independently restores its own A20/B50 ownership.
        new_recovery = fund(unchanged, 'later', 70)
        self.assertEqual(dict(new_recovery.live), {'A': 60, 'B': 150})
        self.assertEqual(dict(new_recovery.lot('old').allocated), {'A': 60})

    def test_full_depletion_does_not_erase_old_cursor(self):
        recovered = fund(self.fixture(), 'old', 60)
        depleted = apply_exact_loss(recovered, 'depletion', {'A': 60, 'B': 150})
        self.assertEqual(depleted.cash, 0)
        self.assertEqual(dict(depleted.live), {'A': 0, 'B': 0})
        self.assertEqual(dict(depleted.lot('old').allocated), {'A': 60})
        replay = expected_funding(depleted, 'old', 60)
        self.assertEqual(dict(replay.credit), {'A': 0})
        self.assertEqual(commit_funding(depleted, replay).cash, 0)

    def test_reserve_release_can_allocate_more_than_new_receipt(self):
        state = State.start({}, {'equal': {'A': 1, 'B': 1, 'C': 1}})
        two = fund(state, 'equal', 2)
        self.assertEqual(two.lot('equal').reserved, 2)
        proposal = expected_funding(two, 'equal', 3)
        self.assertEqual(dict(proposal.credit), {'A': 1, 'B': 1, 'C': 1})
        self.assertEqual(sum(value for _, value in proposal.credit), 3)
        self.assertEqual(proposal.after.cash - two.cash, 1)
        self.assertEqual((proposal.reserve_before, proposal.reserve_after), (2, 0))
        self.assertEqual(dict(commit_funding(two, proposal).live), {'A': 1, 'B': 1, 'C': 1})

        # Reserve release still works after an independently divisible later loss.
        eight = fund(state, 'equal', 8)
        self.assertEqual((dict(eight.live), eight.lot('equal').reserved), ({'A': 2, 'B': 2, 'C': 2}, 2))
        lost = apply_exact_loss(eight, 'later', {'A': 1, 'B': 1, 'C': 1})
        self.assertEqual((dict(lost.live), lost.lot('equal').reserved), ({'A': 1, 'B': 1, 'C': 1}, 2))
        nine = fund(lost, 'equal', 9)
        self.assertEqual((dict(nine.live), nine.lot('equal').reserved), ({'A': 2, 'B': 2, 'C': 2}, 0))
        spent = spend_live(nine, 'A', 2)
        replay = expected_funding(spent, 'equal', 9)
        self.assertEqual(dict(replay.credit), {'A': 0, 'B': 0, 'C': 0})
        self.assertEqual(commit_funding(spent, replay).live, spent.live)

    def test_reserves_are_isolated_from_live_outflow_and_other_lots(self):
        state = State.start({}, {'dust': {'A': 1, 'B': 1, 'C': 1}, 'second': {'B': 1}})
        reserved = fund(state, 'dust', 2)
        second = fund(reserved, 'second', 5)
        self.assertEqual(second.lot('dust'), reserved.lot('dust'))
        self.assertEqual(second.cash, 7)
        spent = spend_live(second, 'B', 5)
        self.assertEqual(spent.cash, 2)
        self.assertEqual(spent.lot('dust').reserved, 2)
        self.assertEqual(spent.lot('second').allocated, (('B', 5),))
        with self.assertRaisesRegex(ValueError, 'cannot spend reserve'):
            spend_live(spent, 'B', 1)
        with self.assertRaisesRegex(ValueError, 'invalid exact loss'):
            apply_exact_loss(spent, 'steal-reserve', {'A': 1})
        with self.assertRaisesRegex(ValueError, 'cash !='):
            replace(spent, cash=3)
        proposal = expected_funding(reserved, 'second', 5)
        with self.assertRaisesRegex(ValueError, 'source-lot reserves'):
            validate_observed(proposal, dict(proposal.after.live), 7, {'dust': 0, 'second': 2})

    def test_repeat_commit_stale_prestate_and_decreasing_funding(self):
        state = self.fixture()
        proposal = expected_funding(state, 'old', 60)
        self.assertEqual(proposal, expected_funding(state, 'old', 60))
        credited = commit_funding(state, proposal)
        with self.assertRaisesRegex(ValueError, 'stale prestate'):
            commit_funding(credited, proposal)
        changed = spend_live(state, 'B', 1)
        with self.assertRaisesRegex(ValueError, 'stale prestate'):
            commit_funding(changed, proposal)
        with self.assertRaisesRegex(ValueError, 'decreasing'):
            expected_funding(credited, 'old', 59)
        noop = expected_funding(credited, 'old', 60)
        same_balances = commit_funding(credited, noop)
        self.assertEqual(same_balances.live, credited.live)
        with self.assertRaisesRegex(ValueError, 'stale prestate'):
            commit_funding(same_balances, noop)

    def test_invalid_authentication_domain_and_loss_vectors_are_rejected(self):
        for weights in ({}, {'A': 0}, {'A': -1}, {'A': True}):
            with self.subTest(weights=weights), self.assertRaises(ValueError):
                State.start({}, {'bad': weights})
        state = self.fixture()
        for amount in (-1, True, 1.5):
            with self.subTest(amount=amount), self.assertRaises(ValueError):
                expected_funding(state, 'old', amount)
        with self.assertRaisesRegex(ValueError, 'unknown source'):
            expected_funding(state, 'absent', 1)
        with self.assertRaisesRegex(ValueError, 'duplicate owner'):
            LossLot('duplicate', (('A', 1), ('A', 2)), 0, (('A', 0),))
        with self.assertRaisesRegex(ValueError, 'cursor'):
            LossLot('bad-cursor', (('A', 100),), 60, (('A', 40),))
        with self.assertRaises(FrozenInstanceError):
            state.lot('old').funded = 1
        fractional = State.start({'A': 1, 'B': 2}, {})
        with self.assertRaisesRegex(ValueError, 'not exactly proportional/divisible'):
            apply_exact_loss(fractional, 'no-rounding-choice', {'B': 1})
        for losses in ({'B': 151}, {'A': 1}, {'B': -1}):
            with self.subTest(losses=losses), self.assertRaises(ValueError):
                apply_exact_loss(state, 'invalid', losses)
        with self.assertRaisesRegex(ValueError, 'duplicate source'):
            apply_exact_loss(state, 'old', {'B': 1})

    def test_exhaustive_pointwise_funding_algebra_30940_cases(self):
        cases = 0
        for count in range(1, 5):
            owners = tuple('ABCD'[:count])
            for weights in product(range(1, 5), repeat=count):
                base = State.start({}, {'lot': dict(zip(owners, weights))})
                total = sum(weights)
                for funded in range(13):
                    state = fund(base, 'lot', funded)
                    old = tuple(funded * weight // total for weight in weights)
                    for target in range(funded, 13):
                        proposal = expected_funding(state, 'lot', target)
                        new = tuple(target * weight // total for weight in weights)
                        expected_credit = tuple(b - a for a, b in zip(old, new))
                        self.assertEqual(tuple(value for _, value in proposal.credit), expected_credit)
                        self.assertEqual(proposal.reserve_before, funded - sum(old))
                        self.assertEqual(proposal.reserve_after, target - sum(new))
                        self.assertTrue(0 <= proposal.reserve_after < count)
                        self.assertEqual(sum(expected_credit) + proposal.reserve_after - proposal.reserve_before,
                                         target - funded)
                        after = commit_funding(state, proposal)
                        self.assertEqual(after.cash, target)
                        self.assertEqual(tuple(dict(after.live)[owner] for owner in owners), new)
                        self.assertEqual(state.lot('lot').allocated, tuple(zip(owners, old)))
                        cases += 1
        self.assertEqual(cases, 30940)  # (4+16+64+256) * 91 funding intervals.


if __name__ == '__main__':
    unittest.main()
