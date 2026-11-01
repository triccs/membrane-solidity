"""Adversarial-gaming lens on the Pre-Committed Guard + co-pay design (stdlib, seeded).
Every market / gas / behaviour input is an ASSUMPTION. Code constants cite CII paths in comments.
Parts:
  1. Launch config (NO price attribution, as the design defers it to MBRN > ~$1.1-1.6):
     self-keeper flash loop  borrow->fire->redeposit->borrow ... inside one tx.
  2. Hardened config (attribution + 10%/epoch per-position cap): self-keeping W-sitter harvest of
     price-driven down-legs, re-lever laundered by checkpoint() (allowed whenever LTV < W).
  3. Third-party keeper economics under in-kind settlement at a 1h TWAP: rational abstention in
     falling markets and sniping on rebounds.
"""
import math, random

M, W, BUCKET = 0.80, 0.72, 5000.0          # maxLTV WETH, W = M - 8pp, BUDGET_BORROWER (MAIN PointsSystemV2.sol:67)
ORGANIC = {"default-on normal": 189.0e3, "100% normal": 240.4e3, "default-on crash": 208.9e3}  # guard_sim F
ETH_USD = 3000.0

print("== 1. Launch config: self-keeper flash loop (no attribution; per-position cap absent or sampled at fire) ==")
print("  loop = borrow to trigger (borrow gate is avgMaxLtv, Cdp.sol:1920-1923) -> fire as own keeper (bonus is a")
print("  self-transfer; in-kind settlement has no AMM leg) -> redeposit collateral -> repeat. Debt lives intra-tx: no interest.")
trig, tgt = 0.79, 0.72
for gas_loop in (1.0e6, 1.5e6):
    loops = int(30e6 // gas_loop)
    for gwei in (20, 2):
        cost_tx = loops * gas_loop * gwei * 1e-9 * ETH_USD
        for V in (1e6, 10e6):
            wgt = loops * V * (trig - max(tgt, W))
            org = ORGANIC["default-on normal"]
            share = wgt / (wgt + org)
            prof = {p: share * BUCKET * p - cost_tx for p in (0.25, 1.0, 5.0)}
            print(f"  gas/loop {gas_loop/1e6:.1f}M loops/tx {loops:2d} gas {gwei:2d}gwei  coll ${V/1e6:4.0f}M  weight ${wgt/1e6:6.2f}M"
                  f"  share {share:6.1%}  tx cost ${cost_tx:7,.0f}  cost/$weight {cost_tx/wgt:.4%}"
                  f"  profit/epoch @$0.25 ${prof[0.25]:7,.0f} @$1 ${prof[1.0]:7,.0f} @$5 ${prof[5.0]:8,.0f}")
print("  Cost is flat in collateral size (flash collateral works: no same-block guard in Cdp; withdraw only needs")
print("  requireWithdrawAllowed + isPriceSafe, Cdp.sol:1655-1661). One tx per epoch takes 90-99% of the bucket.")

# ---------------------------------------------------------------- price paths (hourly, same family as guard_sim)
SIGMA, NH = 0.70, 24 * 360


def path(seed, vm=1.0):
    rng = random.Random(seed)
    dt, x, p = 1 / 8760, 0.0, [1.0]
    for _ in range(NH):
        j = rng.gauss(-0.05, 0.04) if rng.random() < 4.0 * dt else 0.0
        x += -0.5 * (SIGMA * vm) ** 2 * dt + SIGMA * vm * math.sqrt(dt) * rng.gauss(0, 1) + j
        p.append(math.exp(x))
    return [p[0]] + [(p[h - 1] + p[h]) / 2 for h in range(1, NH + 1)]


print()
print("== 2. Hardened config: self-keeping W-sitter (attribution ON, cap 10% of collateral value per epoch) ==")
print("  Farmer parks at W-0.1pp, self-fires when TWAP-LTV >= trigger (credit V*(min(L,M)-max(tgt,W)), price-driven so")
print("  attribution passes), redeposits, and after any rise re-borrows to W-0.1pp + checkpoint() (allowed: LTV < W).")
CAP = 0.10
rows = []
for trig in (0.79, 0.76):
    for vm, lab in ((1.0, "sigma 70%"), (1.6, "sigma 112%")):
        wk_unc, wk_cap, binds, acts = [], [], 0, []
        for seed in range(1, 9):
            tw = path(100 + seed, vm)
            Q = 1.0
            D = (W - 0.001) * Q * tw[0]
            ep_w, ep_a = 0.0, 0
            for h in range(1, NH + 1):
                V = Q * tw[h]
                L = D / V
                if L >= trig:
                    ep_w += (min(L, M) - max(0.72, W))  # weight per $ of V (V cancels: report per $ collateral)
                    D = 0.72 * V                          # fire to target; collateral redeposited (self-keeper)
                    ep_a += 1
                elif L < W - 0.005:
                    D = (W - 0.001) * V                   # re-lever + checkpoint
                    ep_a += 1
                if h % 720 == 0:
                    wk_unc.append(ep_w)
                    wk_cap.append(min(ep_w, CAP))
                    binds += ep_w > CAP
                    acts.append(ep_a)
                    ep_w, ep_a = 0.0, 0
        n = len(wk_unc)
        r = dict(trig=trig, lab=lab, unc=sum(wk_unc) / n, cap=sum(wk_cap) / n, bind=binds / n, acts=sum(acts) / n)
        rows.append(r)
        print(f"  trigger {trig:.2f} {lab:10s}: weight per $ collateral per epoch  uncapped {r['unc']:6.2%}  capped {r['cap']:6.2%}"
              f"  cap binds {r['bind']:5.1%} of epochs  self-actions/epoch {r['acts']:5.1f}")
ORG_PER_COLL = 189.0e3 / (20e6 / 0.577)
print(f"  organic default-on weight per $ collateral per epoch ~ {ORG_PER_COLL:.2%} ($189K / ~$34.7M collateral at mean LTV 0.577, assumed)")
w = rows[0]["cap"]
print(f"  => a W-sitter earns ~{w / ORG_PER_COLL:.0f}x organic weight per $ of collateral (trigger 0.79, sigma 70%).")
acts = rows[0]["acts"]
print("  Single self-keeping W-sitter (trigger 0.79, sigma 70%, capped), gas = actions x 0.6M gas, ETH $3k:")
for Vf in (2e6, 10e6):
    for gwei in (20, 2):
        gas_ep = acts * 0.6e6 * gwei * 1e-9 * ETH_USD
        wf = Vf * w
        org = ORGANIC["default-on normal"]
        sh = wf / (wf + org)
        print(f"    collateral ${Vf/1e6:4.0f}M gas {gwei:2d}gwei: weight ${wf/1e3:6.0f}K/epoch  bucket share {sh:5.1%}"
              f"  gas ${gas_ep:6,.0f}/epoch  cost/$weight {gas_ep/wf:6.3%}  MBRN/epoch {sh*BUCKET:5.0f}"
              f"  breakeven MBRN ${gas_ep/(sh*BUCKET):.3f}")
print("  Equilibrium entry (farmers enter until prize per $weight = cost per $weight; $10M positions):")
for lab, c_epoch in (("covered debt (CS-1 zero interest, Cdp.sol:5085-5098), gas 20gwei", None),
                     ("uncovered debt at 4%/yr (interest counted as farm cost)", 0.72 * 0.04 / 12)):
    for p in (0.25, 1.0, 5.0):
        org = ORGANIC["default-on normal"]
        if c_epoch is None:
            c = acts * 0.6e6 * 20e-9 * ETH_USD / (10e6 * w)
        else:
            c = c_epoch / w
        F = max(0.0, BUCKET * p / c - org)
        print(f"    {lab:62s} MBRN ${p:<4}: cost/$weight {c:6.3%}  farm share {F / (F + org):6.1%}"
              f"  farm collateral ${F / w / 1e6:7.1f}M")

print()
print("== 3. Third-party keeper margin at fire, in-kind at 1h TWAP (minute paths, 1h arithmetic TWAP) ==")
print("  keeper margin = (1+bonus)*spot/TWAP - 1 - exit slippage(0.3%); bonus 0.5%. Fire events = TWAP falls 7.7%")
print("  (W 0.72 -> trigger 0.78) from the last reset level; reset after each fire or on any new TWAP high.")


def minute_path(seed, vm, crash):
    rng = random.Random(seed)
    n = 60 * 24 * 365
    dt = 1 / (8760 * 60)
    x, p = 0.0, [1.0]
    h0 = 60 * 24 * 150
    for k in range(n):
        sh = 0.0
        if crash and h0 <= k < h0 + 360:
            sh = -0.03 / 60                               # -3%/h for 6h
        if crash and h0 + 360 <= k < h0 + 420:
            sh = -0.14 / 60                               # -14% hour
        j = rng.gauss(-0.05, 0.04) if rng.random() < 4.0 * dt else 0.0
        x += -0.5 * (SIGMA * vm) ** 2 * dt + SIGMA * vm * math.sqrt(dt) * rng.gauss(0, 1) + j + sh
        p.append(math.exp(x))
    return p


for crash, vm, lab in ((False, 1.0, "normal  "), (True, 1.6, "crash   ")):
    neg, snipe, tot, margins = 0, 0, 0, []
    for seed in range(1, 4):
        p = minute_path(500 + seed, vm, crash)
        run = sum(p[:60])
        ref = run / 60
        for k in range(60, len(p), 15):                  # keepers look every 15 min
            run = sum(p[k - 60:k])
            T = run / 60
            if T > ref:
                ref = T
            if T <= ref * (0.72 / 0.78):
                S = p[k]
                m = 1.005 * S / T - 1 - 0.003
                margins.append(m)
                tot += 1
                neg += m < 0
                snipe += S / T > 1.0
                ref = T
    margins.sort()
    med = margins[len(margins) // 2]
    p10 = margins[len(margins) // 10]
    print(f"  {lab} fire events {tot:4d}  keeper margin < 0 (rational abstain) {neg / tot:5.1%}  "
          f"median margin {med:+.2%}  p10 {p10:+.2%}  spot>TWAP at fire (owner sells below spot) {snipe / tot:5.1%}")
print("  Liquidation keepers on the same position get a caller ramp up to 20% (LE :1553-1566) + LQ premiums,")
print("  so a keeper who is also a liquidator prefers to let a 0.78-0.80 position drift into liquidation.")
