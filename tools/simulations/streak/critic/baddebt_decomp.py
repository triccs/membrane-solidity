"""Critic check: decompose T1/T2 crash bad-debt increase vs NONE (med kappa, $1, 5K)."""
import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import streak_sim as S
from multiprocessing import Pool

def none_run(args):
    rg, sd = args
    return S.run_case((rg, sd, "NONE", "-", 0.0, 0.0, 0.0, None, None))

def detail(args):
    rg, sd, treat, Vb = args
    W = S.world(rg, sd)
    ce = (W["h0"] // S.STEP_H) // S.EPOCH_STEPS
    out = []
    for b in W["bors"]:
        r0 = S.sim_pos(b, S.respond(b, "NONE", 0, 0, 0, Vb), W[b["asset"]])
        beh = S.respond(b, treat, 0.3, 1.0, S.BUCKET, Vb)
        r1 = S.sim_pos(b, beh, W[b["asset"]])
        pre0 = any(e < ce for (e, *_ ) in r0["events"])
        full0pre = any(e < ce and f for (e, _, f, _) in r0["events"])
        full1pre = any(e < ce and f for (e, _, f, _) in r1["events"])
        out.append(dict(asset=b["asset"], type=b["type"], mover=beh["mover"], tgt0=b["tgt"], tgt1=beh["tgt"],
                        trig0=b["trig"], trig1=beh["trig"], repay=b["repay"],
                        bad0=r0["bad"], bad1=r1["bad"], int0=r0["interest"], int1=r1["interest"],
                        pre0=pre0, full0pre=full0pre, full1pre=full1pre,
                        nliq0=len(r0["events"]), nliq1=len(r1["events"])))
    return rg, sd, treat, out

if __name__ == "__main__":
    p = Pool(4)
    n = p.map(none_run, [(rg, sd) for rg in S.REGIMES for sd in S.SEEDS])
    BY = S.BUCKET * S.EPY
    Vb = {"T1": S.mean(BY / o["w1"] for o in n), "T2": S.mean(BY / o["w2"] for o in n)}
    Vb["T4"] = S.mean(BY / o["w4"] * o["w4_turn"] for o in n)
    print("Vb", Vb)
    res = p.map(detail, [("crash", sd, t, Vb) for t in ("T1", "T2") for sd in S.SEEDS])
    for t in ("T1", "T2"):
        agg = {}
        for rg, sd, tr, out in res:
            if tr != t: continue
            for o in out:
                k = (o["type"], o["mover"])
                a = agg.setdefault(k, [0, 0.0, 0.0, 0.0, 0, 0])
                a[0] += 1; a[1] += o["bad1"] - o["bad0"]; a[2] += o["int1"] - o["int0"]
                a[3] += o["bad0"]
                a[4] += 1 if (o["full0pre"] and not o["full1pre"]) else 0
                a[5] += 1 if (o["trig1"] < o["trig0"]) else 0
        print(f"== {t} crash, sum over 8 seeds; key=(type, mover) ==")
        print("type mover  n  dBad(sum/8)  dInt(sum/8)  bad0(sum/8) fullpre_saved  trig_lowered")
        for k in sorted(agg):
            a = agg[k]
            print(k, a[0], round(a[1]/8), round(a[2]/8), round(a[3]/8), a[4], a[5])
        tot = sum(a[1] for a in agg.values())/8
        print("total dBad/seed", round(tot))
        # sign check per position: how many positions raise vs lower bad debt
        up = sum(1 for rg, sd, tr, out in res if tr == t for o in out if o["bad1"] > o["bad0"] + 1)
        dn = sum(1 for rg, sd, tr, out in res if tr == t for o in out if o["bad1"] < o["bad0"] - 1)
        print("positions with bad up / down:", up, dn)
