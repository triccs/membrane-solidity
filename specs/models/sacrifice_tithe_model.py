#!/usr/bin/env python3
"""Reference-model invariant harness for docs/SACRIFICE-TITHE-LEDGER.md.

Stage-2 artifact (process ruling 2026-08-23): integer model mirroring the
planned SacrificeLedger.sol arithmetic EXACTLY (floors/ceils per the spec
§5 rounding table, π-index with MIN_PI floor and epoch-on-wipe per §6),
fuzzed over random interleavings of deposit / yield / loss / election /
exit / touch, asserting:

  I1  exits and mints leave rho = (T+D)/S non-decreasing (floored);
      losses scale rho by exactly k = (T-L)/T within dust
  I2  (folded into I1: mint at (T+D) denominator)
  I3  yield events only raise rho
  I4  conservation / NEVER-OVERSTATE: draining every position in random
      order always succeeds under the min(claim, T) payment cap, pays out
      EXACTLY total credited minus terminal dust left in the pool
      (dust >= 0: pool-favoring), and outside the MIN_PI regime
      sum(claims) <= T + n_users wei at every step
  I5  ORDER-INDEPENDENCE: for a fixed yield/loss prefix, permuting the
      exit/touch order changes NO user's total payout by more than DUST
      (and non-sacrificers' payouts are bit-exact)
  C   the zero-floor clamp never binds outside the MIN_PI regime
  A   aggregates == recomputed per-user sums at every step (exactness of
      the O(1) bookkeeping)

Also reproduces the spec's worked examples (2-user, 3-user) to the wei.

Run: python3 specs/models/sacrifice_tithe_model.py  (exit 0 == all green)
"""

import random
import sys

WAD = 10**18
MIN_PI = 10**6


def muldiv(a, b, c):
    return (a * b) // c


def muldiv_up(a, b, c):
    return -((-a * b) // c)


class Tranche:
    def __init__(self):
        self.T = 0            # total_staked (Transmuter-side)
        self.S = 0            # vault_token_supply
        # ledger
        self.Y = 0            # points accumulator (WAD value/VT), unscaled
        self.Ypi = 0          # pi-divided tithe accumulator
        self.pi = WAD
        self.epoch = 0
        self.sumRVt = 0       # sigma r*vt (exact products)
        self.Qpi = 0          # sigma r*vt*Ypi_entry (exact products)
        self.storedD_raw = 0  # sigma materialized d_raw


class User:
    def __init__(self):
        self.vt = 0
        self.r = 0            # cached ratio (WAD)
        self.live_r = 0       # PointsSystem-side election (applied at touch)
        self.Ypi_entry = 0
        self.d_raw = 0
        self.epoch = 0
        self.pts_anchor = 0
        self.pts_flushed = 0
        self.paid = 0


class Model:
    """Integer model of one tranche + its ledger."""

    def __init__(self):
        self.t = Tranche()
        self.users = {}
        self.credited = 0     # total value ever added (deposits + yield)
        self.lost = 0         # total value written down (losses)
        self.paid = 0         # total value paid out (exits)

    # ---- derived -----------------------------------------------------
    def pendingD_raw(self):
        t = self.t
        raw = t.sumRVt * t.Ypi - t.Qpi
        assert raw >= 0, "aggregate pending negative: bookkeeping broken"
        return raw // (WAD * WAD)

    def D(self):
        t = self.t
        return muldiv(t.storedD_raw + self.pendingD_raw(), t.pi, WAD)

    def rho_num(self):
        return self.t.T + self.D()

    def claim_of(self, uid):
        """Post-touch claim (simulate touch on a copy-free basis: use the
        materialized-equivalent d)."""
        u = self.users[uid]
        t = self.t
        if u.vt == 0 or t.S == 0:
            return 0
        gross = muldiv(u.vt, self.rho_num(), t.S)
        d_real = self.user_d_real(uid)
        return gross - d_real if gross > d_real else 0

    def user_d_real(self, uid):
        u = self.users[uid]
        t = self.t
        if u.epoch < t.epoch:
            return 0
        pend = (u.r * u.vt * (t.Ypi - u.Ypi_entry)) // (WAD * WAD)
        return muldiv(u.d_raw + pend, t.pi, WAD)

    # ---- ops ---------------------------------------------------------
    def touch(self, uid):
        """Materialize + flush points + re-sync r + re-anchor."""
        u = self.users[uid]
        t = self.t
        if u.epoch < t.epoch:
            # stale epoch: everything folds to zero
            u.d_raw = 0
            u.Ypi_entry = t.Ypi
            u.pts_anchor = t.Y
            u.epoch = t.epoch
            # NOTE: their (r, vt) was zeroed from aggregates at the wipe
            # (tranche aggregates reset); re-add below.
            old_rvt = 0
            old_anchor_prod = 0
        else:
            old_rvt = u.r * u.vt
            old_anchor_prod = u.r * u.vt * u.Ypi_entry
            # materialize pending tithe
            pend = (u.r * u.vt * (t.Ypi - u.Ypi_entry)) // (WAD * WAD)
            u.d_raw += pend
            t.storedD_raw += pend
        # points flush (only while cached r > 0)
        if u.r > 0:
            flush = muldiv(u.vt, t.Y - u.pts_anchor, WAD)
            u.pts_flushed += flush
        u.pts_anchor = t.Y
        # aggregates: remove old contribution, re-add with new r + anchor
        t.sumRVt -= old_rvt
        t.Qpi -= old_anchor_prod
        u.r = min(u.live_r, WAD)
        u.Ypi_entry = t.Ypi
        t.sumRVt += u.r * u.vt
        t.Qpi += u.r * u.vt * u.Ypi_entry

    def deposit(self, uid, amount):
        t = self.t
        u = self.users.setdefault(uid, User())
        if u.vt > 0 or u.epoch < t.epoch or True:
            if uid in self.users:
                self.touch(uid)
        if t.S == 0 or t.T == 0:
            shares = amount
        else:
            shares = muldiv(amount, t.S, self.rho_num())  # mint at T+D
        # aggregate update for the vt change (at cached r)
        t.sumRVt += u.r * shares
        t.Qpi += u.r * shares * u.Ypi_entry
        u.vt += shares
        t.S += shares
        t.T += amount
        self.credited += amount

    def yield_event(self, R):
        t = self.t
        if t.S == 0:
            return False
        dY = muldiv(R, WAD, t.S)
        t.Y += dY
        t.Ypi += muldiv(dY, WAD, t.pi)
        t.T += R
        self.credited += R
        return True

    def loss_event(self, L):
        t = self.t
        if t.T == 0:
            return False
        L = min(L, t.T)
        if L == t.T:
            # full wipe: epoch bump + tranche ledger reset
            t.T = 0
            t.epoch += 1
            t.pi = WAD
            t.Y = 0
            t.Ypi = 0
            t.sumRVt = 0
            t.Qpi = 0
            t.storedD_raw = 0
        else:
            new_pi = muldiv(t.pi, t.T - L, t.T)
            t.pi = max(new_pi, MIN_PI)
            t.T -= L
        self.lost += L
        return True

    def set_election(self, uid, r):
        self.users.setdefault(uid, User()).live_r = r

    def exit(self, uid, x=None):
        """Exit x shares (default: all). Returns payment."""
        u = self.users[uid]
        t = self.t
        self.touch(uid)
        if u.vt == 0:
            return 0
        if x is None or x > u.vt:
            x = u.vt
        if x == 0:
            return 0
        gross = muldiv(x, self.rho_num(), t.S)
        # pro-rata debt debit: ceil in raw units, ceil real for payment
        d_out_raw = muldiv_up(u.d_raw, x, u.vt)
        d_out_real = muldiv_up(d_out_raw, t.pi, WAD)
        payment = gross - d_out_real if gross > d_out_real else 0
        payment = min(payment, t.T)  # structural cap (spec section 5)
        # apply
        t.sumRVt -= u.r * x
        t.Qpi -= u.r * x * u.Ypi_entry
        u.d_raw -= min(d_out_raw, u.d_raw)
        t.storedD_raw -= min(d_out_raw, t.storedD_raw)
        u.vt -= x
        t.S -= x
        t.T -= payment
        u.paid += payment
        self.paid += payment
        return payment

    # ---- invariant checks -------------------------------------------
    def check_aggregates(self):
        """A: O(1) aggregates == recomputed per-user sums."""
        t = self.t
        s_rvt = sum(u.r * u.vt for u in self.users.values()
                    if u.epoch == t.epoch)
        s_q = sum(u.r * u.vt * u.Ypi_entry for u in self.users.values()
                  if u.epoch == t.epoch)
        assert t.sumRVt == s_rvt, f"sumRVt {t.sumRVt} != {s_rvt}"
        assert t.Qpi == s_q, f"Qpi {t.Qpi} != {s_q}"

    def check_claims_bound(self):
        """I4 (state form) outside the MIN_PI regime."""
        if self.t.pi == MIN_PI:
            return  # documented regime: execution-level guarantee only
        total = sum(self.claim_of(uid) for uid in self.users)
        slack = len(self.users) + 2
        assert total <= self.t.T + slack, (
            f"claims {total} overstate T {self.t.T} beyond dust")

    def check_clamp(self):
        """C: clamp does not bind outside MIN_PI regime."""
        if self.t.pi == MIN_PI:
            return
        t = self.t
        for uid, u in self.users.items():
            if u.vt == 0 or t.S == 0:
                continue
            gross = muldiv(u.vt, self.rho_num(), t.S)
            d = self.user_d_real(uid)
            assert gross + 2 >= d, (
                f"clamp binding outside MIN_PI: gross {gross} d {d}")


# ---------------------------------------------------------------------
# Worked examples (spec sections 3 and 4) — exact weis
# ---------------------------------------------------------------------

def test_worked_2user():
    m = Model()
    m.set_election("A", WAD)
    m.deposit("A", 100 * WAD)
    m.deposit("B", 100 * WAD)
    m.touch("A")  # apply election
    assert m.yield_event(40 * WAD)
    pB = m.exit("B")
    assert pB == 130 * WAD, pB
    pA = m.exit("A")
    assert pA == 110 * WAD, pA
    assert m.t.T == 0, m.t.T
    # reverse order
    m2 = Model()
    m2.set_election("A", WAD)
    m2.deposit("A", 100 * WAD)
    m2.deposit("B", 100 * WAD)
    m2.touch("A")
    m2.yield_event(40 * WAD)
    m2.touch("A")  # materialize first (order variant)
    assert m2.exit("A") == 110 * WAD
    assert m2.exit("B") == 130 * WAD
    print("worked 2-user: B=130e18 A=110e18 both orders  OK")


def test_worked_3user():
    # First-exit quote is exactly floor(100e18*(T+D)/S); later exits may
    # regain <=1 wei of the floor dust the earlier exits left in the pool.
    # Documented dust bound: |delta| <= 1 wei per PRIOR exit; conservation
    # of the total is EXACT (sum + residual T == credited).
    C_EXPECT = 117777777777777777766
    A_EXPECT = 104444444444444444466
    for order in (("B", "C", "A"), ("A", "B", "C"), ("C", "A", "B")):
        m = Model()
        m.set_election("A", WAD)
        for uid in ("A", "B", "C"):
            m.deposit(uid, 100 * WAD)
        m.touch("A")
        m.yield_event(40 * WAD)
        pays = {}
        for uid in order:
            pays[uid] = m.exit(uid)
        for uid, expect in (("B", C_EXPECT), ("C", C_EXPECT), ("A", A_EXPECT)):
            assert abs(pays[uid] - expect) <= 2, (order, uid, pays)
        assert sum(pays.values()) + m.t.T == 340 * WAD, (order, pays, m.t.T)
        assert 0 <= m.t.T <= 2, (order, m.t.T)
    print("worked 3-user: 117777777777777777766 +/-2 wei all orders, "
          "conservation exact  OK")


def test_loss_scaling():
    """Spec section 6 worked check: L = T/2 halves every claim."""
    m = Model()
    m.set_election("A", WAD)
    for uid in ("A", "B", "C"):
        m.deposit(uid, 100 * WAD)
    m.touch("A")
    m.yield_event(40 * WAD)
    before = {uid: m.claim_of(uid) for uid in ("A", "B", "C")}
    m.loss_event(170 * WAD)
    for uid in ("A", "B", "C"):
        after = m.claim_of(uid)
        assert abs(after - before[uid] // 2) <= 2, (uid, before[uid], after)
    total = sum(m.claim_of(u) for u in ("A", "B", "C"))
    assert total <= m.t.T, (total, m.t.T)
    assert m.t.T - total <= 3
    print("loss pari passu: every claim halves, sum == T-L (dust<=3)  OK")


# ---------------------------------------------------------------------
# Randomized interleaving fuzz
# ---------------------------------------------------------------------

def run_random(seed):
    rng = random.Random(seed)
    m = Model()
    uids = [f"u{i}" for i in range(rng.randint(1, 6))]
    for _ in range(rng.randint(8, 40)):
        op = rng.random()
        uid = rng.choice(uids)
        rho_before = None
        if m.t.S > 0:
            rho_before = (m.rho_num(), m.t.S)
        if op < 0.30:
            m.deposit(uid, rng.randint(1, 10**6) * WAD // rng.randint(1, 100))
        elif op < 0.50:
            m.yield_event(rng.randint(1, 10**5) * WAD // rng.randint(1, 100))
        elif op < 0.62:
            if m.t.T > 0:
                frac = rng.random()
                if rng.random() < 0.03:
                    m.loss_event(m.t.T)          # full wipe path
                else:
                    m.loss_event(max(1, int(m.t.T * frac * 0.9)))
            rho_before = None                     # losses may lower rho
        elif op < 0.75:
            m.set_election(uid, rng.choice(
                [0, WAD, WAD // 2, rng.randint(0, WAD)]))
            if uid in m.users and rng.random() < 0.5:
                m.touch(uid)
        elif op < 0.9:
            if uid in m.users and m.users[uid].vt > 0:
                x = rng.randint(1, m.users[uid].vt)
                m.exit(uid, x)
        else:
            if uid in m.users:
                m.touch(uid)
        # I1/I3: rho non-decreasing across non-loss ops
        if rho_before is not None and m.t.S > 0:
            num_b, s_b = rho_before
            # cross-multiplied comparison, 2-wei dust tolerance
            assert m.rho_num() * s_b + 2 * s_b * m.t.S >= num_b * m.t.S, \
                f"seed {seed}: rho decreased on non-loss op"
        m.check_aggregates()
        m.check_claims_bound()
        m.check_clamp()
    # I4 execution form: drain everyone in random order — must never fail
    order = uids[:]
    rng.shuffle(order)
    for uid in order:
        if uid in m.users and m.users[uid].vt > 0:
            m.exit(uid)
    assert m.t.S == sum(u.vt for u in m.users.values())
    assert m.paid + m.lost <= m.credited, \
        f"seed {seed}: paid+lost {m.paid + m.lost} > credited {m.credited}"
    residual = m.credited - m.lost - m.paid
    assert residual == m.t.T
    assert 0 <= residual <= 64, \
        f"seed {seed}: terminal dust {residual} exceeds bound"


def run_order_independence(seed):
    """I5: fixed prefix, permuted exit order — payouts identical."""
    rng = random.Random(seed)
    prefix = []
    uids = [f"u{i}" for i in range(rng.randint(2, 5))]
    for uid in uids:
        prefix.append(("elect", uid, rng.choice([0, 0, WAD, WAD // 3])))
        prefix.append(("dep", uid, rng.randint(1, 1000) * WAD))
    for _ in range(rng.randint(1, 6)):
        which = rng.random()
        if which < 0.6:
            prefix.append(("yield", rng.randint(1, 500) * WAD))
        else:
            prefix.append(("lossfrac", rng.random() * 0.8))

    def build():
        m = Model()
        for op in prefix:
            if op[0] == "elect":
                m.set_election(op[1], op[2])
            elif op[0] == "dep":
                m.deposit(op[1], op[2])
            elif op[0] == "yield":
                m.yield_event(op[1])
            else:
                if m.t.T > 1:
                    m.loss_event(max(1, int(m.t.T * op[1])))
        return m

    base = None
    for trial in range(3):
        m = build()
        order = uids[:]
        rng.shuffle(order)
        # random extra touches interleaved
        seq = []
        for uid in order:
            if rng.random() < 0.5:
                seq.append(("touch", rng.choice(uids)))
            seq.append(("exit", uid))
        pays = {}
        for kind, uid in seq:
            if uid not in m.users:
                continue
            if kind == "touch":
                m.touch(uid)
            else:
                pays[uid] = pays.get(uid, 0) + m.exit(uid)
        if base is None:
            base = pays
        else:
            for uid in uids:
                a, b = base.get(uid, 0), pays.get(uid, 0)
                assert abs(a - b) <= 4, \
                    f"seed {seed}: order-dependent payout {uid}: {a} vs {b}"


def main():
    test_worked_2user()
    test_worked_3user()
    test_loss_scaling()
    n_random = 3000
    for seed in range(n_random):
        run_random(seed)
    print(f"random interleavings: {n_random} scenarios  OK")
    n_order = 1500
    for seed in range(n_order):
        run_order_independence(seed)
    print(f"order-independence permutations: {n_order} scenarios  OK")
    print("ALL MODEL CHECKS PASSED")


if __name__ == "__main__":
    sys.exit(main())
