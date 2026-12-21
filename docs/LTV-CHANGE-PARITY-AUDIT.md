
---

## 7. Ruling and build (added 2026-09-22)

The memo above asked for a ruling on rows 1, 3, 5, 5b and 5c. It arrived, and
it changed the shape: **not a decrease delay, a symmetric change cap.**

### 7.1 The ruling

**Owner, 2026-09-22** (board entry "LTV changes get a 5% CHANGE CAP"):

> "It should be a 5% change cap" … "I want defaults"

and, on what may happen inside an open window, verbatim:

> "the LTV can move within the update window but it can't move lower if it's
> moving down and it can't move higher if it's moving up; it can pull back but
> it can't push harder in either direction."

So: **5 percentage points per 14-day window, ABSOLUTE and SYMMETRIC**,
replacing the 2026-09-20 "14-day decrease delay, increases immediate" that §3
row 1 recorded as RULED. Absolute rather than relative because the limited
quantity is itself a ratio: a 5% *relative* cap would be 4.8 pp at a 96% cap
and 1 pp at a 20% bootstrap LTV, letting the assets with the least Disco
coverage move slowest out of a bad listing.

A search for any prior record of the in-window direction lock found none —
not in `AGENT_BOARD.md`, `03-KNOWN-BY-DESIGN.md`, `docs/`, `specs/`,
membrane-core or membrane-app. The untracked Rust `LTV_STATE_MACHINE.md:70-73`
does the OPPOSITE downward (its WAITING state tracks Disco exactly, so a
staged decrease can deepen). **The board entry and this section are the ruling
of record.**

### 7.2 What was built

Branch `feat/ltv-change-cap` off `master` = `10626e40`.

| Row (§3) | Ruling | Built |
|---|---|---|
| 1 — decrease delay | SUPERSEDED by the 5 pp / 14 d symmetric cap | `Collateral.pokeLtv` + `LtvGlide`; the old `currentMaxLTV` body is renamed `targetMaxLTV`, and `currentMaxLTV` keeps its signature and returns `applied + committed × min(1, elapsed/14 d)` |
| 2 — increase immediacy | REVERSED: increases are rate-limited too | same mechanism, symmetric |
| 3 — per-change magnitude cap | NOW EXISTS (port-only) | `MAX_LTV_MOVE_PER_PERIOD = 5e16`, `LTV_GLIDE_PERIOD_S = 14 days` (`Constants.sol`) |
| 5 — snapshot refresh at liquidation | RULED, built | `Cdp.liquidate` STEP 2.3 refreshes before `CdpInternal.insolvent` |
| 5b — repay/accrue post-op brick | OWNER APPROVAL 2026-09-22 ("yes"), built | Invariant B is now a NO-WORSE rule; the assert is REMOVED from `accrue` |
| 5c — deposit refreshes one denom | built | `Cdp.deposit` STEP 2.4 refreshes ALL denoms |
| 8 — dead switching constants, `createQueue` | OUT OF SCOPE | cleanup chip stands |
| 13 — below-floor fallback cliff | bounded, not removed | the cliff moves `targetMaxLTV`; the line glides |

The mechanism, precisely: per-asset `{uint128 applied, int128 committed,
uint64 windowStart, bool seeded}`. `applied` is the settled line and moves
ONLY at a window close, so it provably moves ≤ 5 pp per 14 d in both
directions. `committed` is the signed offset in flight, `|committed| ≤ 5e16` at
every write. `pokeLtv` is permissionless, idempotent, and writes only on a real
state change (it sits on the liquidation hot path). Inside an open window
`committed` may only shrink toward zero, and `windowStart` is not reset — a
pull-back must not buy a longer runway. Every registration path seeds
`applied = temp_ltv`.

**One consequence worth stating plainly, because it is not the naive bound.**
The SETTLED line moves ≤ 5 pp per window. The LIVE line does not obey that
across a direction flip: if an up-glide is in flight and the target crashes
past `applied`, `committed` snaps to 0 and the live value drops back to
`applied` in one block — so between two observations less than a window apart
the live line can fall by up to ~10 pp. It can never fall BELOW `applied`.
That is the ruling's "it can pull back": what is revoked is an increase that
had not yet settled. It is rowed as `CAPITAL_LOSS_SURFACE` COL-G1(c) and
tested as such, rather than papered over with a bound the code does not meet.

### 7.3 Register rows

- `specs/CAPITAL_LOSS_SURFACE.md` §COL-G — rows **COL-G1** (the glide, two-sided)
  and **COL-G2** (the liquidation refresh, two-sided). Written BEFORE the
  handler, per N2.
- `specs/SPEC_MAP.md` — **`COL.port.ltv_glide`**,
  **`COL.port.ltv_glide_poked_before_use`**, **`CDPP.port.invariant_b_no_worse`**,
  all `<pending-init-sync>`.
- `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` — two entries, dated
  2026-09-22, with the verbatim ruling and the three-way parity picture that
  makes this PORT-ONLY (N4).
- `specs/AUTONOMOUS_COLLATERAL.md` §1 — the onboarding expiry is no longer a
  step; worked 14-window example.

### 7.4 Still open after this ruling

- §5 register candidate: `queryAverageLTV` = MBRN/VT (stake does not move the
  LTV) has still never been registered as its own row.
- §3 row 4: borrowing gates on `max_LTV`, not `max_borrow_LTV`. Untouched here.
  **CLOSED 2026-10-29 (Q41-W1, branch `fix/q41-w1-borrow-ltv-gate`)** under
  owner ruling 2026-09-20: `increaseDebt` and `withdraw` now gate on the
  value-weighted `max_borrow_LTV` (`CdpInternal.insolvent(p, prices, true)`);
  `liquidate` still gates on `max_LTV`. Rust parity: `positions.rs:498-507,
  1700-1708`, `query.rs:986` (new-age-cdp `c87c2ff`).
- §3 row 7: `setAssetLtvSupplyFloor` outside the timelock. The glide now bounds
  its blast radius to 5 pp per window, which is a real mitigation, but the
  lever itself is unchanged.
- §3 row 8: the four dead switching constants and `createQueue`. Cleanup chip.
- Landing copy: the post-ruling sentence is NOT the one §4 drafted. It may now
  say that a change of any size, in either direction, takes at least 14 days
  per 5 percentage points — and must still never claim that stake moves the
  LTV (row 10) or that there is a band below the cap (row 8).
