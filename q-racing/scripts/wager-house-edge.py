#!/usr/bin/env python3
"""Ghost-wager house edge (research/wager-house-edge.md).

The BYTES daily ghost wager in src/WorldLoops.sol is double-or-nothing (owner
rulings 2026-10-03; the trial-track wager is retired and its track is drawn
at settle since 2026-10-04): the stake S (1..R, R = the world's dailyReward) is burned
at commit, a WIN mints 2S, a LOSS mints nothing. Net BYTES burned per wager is
S x (1 - 2p): the house wins iff the betting population's win rate p < 50%.

INPUT: the measured win rates (scripts/wager-rates.js on the byte-exact twin),
merged into script/data/wager-rates.json (`--merge` builds it from the per-world
outputs), and script/data/daily-ghosts.json (the ghost set the rates were
measured against: a ghost re-pick makes the rates STALE until re-measured).
A quick check on another lane's summary numbers needs no per-bud data:
`--means means.json` with {"w1": {"daily": {"CERT": 0.26, "UNTR": 0.002, ...},
"trial": {...}}, ...} (P1 / P2 only).

    python3 scripts/wager-house-edge.py                  # report (held-out)
    python3 scripts/wager-house-edge.py --phase cal      # calibration phase
    python3 scripts/wager-house-edge.py --merge cache/wager-rates-w*-*.json
    python3 scripts/wager-house-edge.py --means picks.json

Exit status 1 if acceptance A1 fails on any world (the rational certified
bettor population does NOT burn BYTES: p_CERT >= 0.50) or the rates are stale,
and - for rates measured in DRAW mode (the track drawn at settle, 2026-10-04)
- if A5 fails: a pre-simulating selective bettor (P4 / P4b / P4h) that bets at
all wins >= 50% of its EVAL races on some world (research/wager-house-edge.md s7).
"""
import argparse
import glob
import json
import os
import random
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
RATES = os.path.join(ROOT, 'script/data/wager-rates.json')
GHOSTS = os.path.join(ROOT, 'script/data/daily-ghosts.json')
DIGITS = '0123456789abcdefghijklmnopqrstuvwxyz'

# P2 MIXED: everyone bets every day, no selection (pre-registered weights)
MIX = {'CERT': 0.40, 'PART': 0.20, 'UNTR': 0.15, 'OFF': 0.10, 'MEM': 0.10, 'BLANK': 0.05}
BETTORS = 100      # report per world per day for this many wallets
BOOT = 2000        # bud-cluster bootstrap replicates
WALLET_BUDS = 9    # P4b: a wallet's slots per world (WorldLoops slot < 9)
R_EX = 40          # an example dailyReward (DEV-NOTES) for the mixed-stake column


# ------------------------------------------------------------------ encoding
def enc_days(pairs):
    return ''.join(DIGITS[a] + DIGITS[b] for a, b in pairs)


def dec_days(s):
    return [(DIGITS.index(s[i]), DIGITS.index(s[i + 1])) for i in range(0, len(s), 2)]


def merge(paths):
    """Per-world wager-rates.js outputs -> the compact committed data file."""
    out = {'_note': ('Ghost-wager win counts measured by scripts/wager-rates.js on the byte-exact JS twin '
                     '(research/wager-house-edge.md). Per bud: `d` = per-day [SELECT wins, EVAL wins] as base-36 '
                     'digit pairs (k/2 seeds each, k = K for CERT, KC for controls); `t` = trial-track wager '
                     '[SELECT wins, EVAL wins (kt/2 seeds each), base-cfg wins (kt/2), wins per other pool draw '
                     '(kp seeds each)]. `summary` = pooled wins / races per arm.'),
           'ghosts': {}, 'phases': {}}
    for p in sorted(paths):
        r = json.load(open(p))
        ph = out['phases'].setdefault(r['phase'], {})
        w = 'w%d' % r['world']
        out['ghosts'][w] = r['ghost']
        cfg = {k: r[k] for k in ('days', 'K', 'KC', 'KT', 'KTC', 'KP', 'KPC', 'trialMaxTicks', 'i0', 'i1')}
        for k in ('draw', 'drawStats'):
            if k in r:
                cfg[k] = r[k]
        arms = {}
        summ = {}
        for a, buds in r['arms'].items():
            cert = a == 'CERT'
            k, kt, kp = (r['K'], r['KT'], r['KP']) if cert else (r['KC'], r['KTC'], r['KPC'])
            rows = []
            dw = dn = tw = tn = bw = bn = pw = pn = 0
            for b in buds:
                row = {'tag': b['tag'], 'd': enc_days(b['daily'])}
                for x in ('races', 'grad'):
                    if x in b:
                        row[x] = b[x]
                dw += sum(x + y for x, y in b['daily'])
                dn += len(b['daily']) * k
                if 'trial' in b:
                    t = b['trial']
                    row['t'] = [t['sel'], t['ev'], t['base'], t['pool']]
                    tw += t['sel'] + t['ev']
                    tn += kt
                    bw += t['base']
                    bn += kt // 2
                    pw += sum(t['pool']) + t['sel'] + t['ev']
                    pn += len(t['pool']) * kp + kt
                rows.append(row)
            arms[a] = rows
            summ[a] = {'daily': [dw, dn], 'buds': len(buds)}
            if tn:
                summ[a].update({'trial': [tw, tn], 'trialBase': [bw, bn], 'trialPool': [pw, pn]})
        ph[w] = {'cfg': cfg, 'summary': summ, 'arms': arms}
    return out


# ------------------------------------------------------------------- stats
def rate(w, n):
    return w / n if n else float('nan')


def boot_ci(per_bud, rng, reps=BOOT):
    """95% CI of the pooled rate, resampling BUDS (each bud = its (wins, n))."""
    if not per_bud:
        return (float('nan'), float('nan'))
    m = len(per_bud)
    vals = []
    for _ in range(reps):
        w = n = 0
        for _ in range(m):
            a, b = per_bud[rng.randrange(m)]
            w += a
            n += b
        vals.append(w / n)
    vals.sort()
    return (vals[int(0.025 * reps)], vals[int(0.975 * reps) - 1])


def net(p):
    """Net BYTES burned per wager, in units of the stake: 1 - 2p (> 0: the house wins)."""
    return 1 - 2 * p


# ------------------------------------------------------------------ models
def daily_models(arms, cfg, rng):
    K, KC = cfg['K'], cfg['KC']
    out = {}
    per = {}
    for a, rows in arms.items():
        k = K if a == 'CERT' else KC
        buds = []
        for r in rows:
            d = dec_days(r['d'])
            buds.append((sum(x + y for x, y in d), len(d) * k))
        per[a] = buds
        w = sum(x for x, _ in buds)
        n = sum(y for _, y in buds)
        out[a] = {'p': rate(w, n), 'n': n, 'buds': len(buds)}
    out['CERT']['ci'] = boot_ci(per['CERT'], rng)
    cert = [dec_days(r['d']) for r in arms['CERT']]
    h = K // 2
    # P3: the best certified bud (SELECT-half mean) scored on its EVAL half
    best = max(range(len(cert)), key=lambda i: sum(x for x, _ in cert[i]))
    out['P3'] = {'tag': arms['CERT'][best]['tag'], 'pSel': sum(x for x, _ in cert[best]) / (len(cert[best]) * h),
                 'p': sum(y for _, y in cert[best]) / (len(cert[best]) * h)}
    # per-bud mean distribution (EVAL half): the share of certified buds that beat the ghost > 50% on average
    means = sorted(sum(y for _, y in c) / (len(c) * h) for c in cert)
    out['budMeans'] = {'min': means[0], 'median': means[len(means) // 2], 'max': means[-1],
                       'over50': sum(1 for m in means if m > 0.5) / len(means)}
    # P4: bet max only on (bud, day) with SELECT estimate > 50%; scored on EVAL
    bets = wins = tot = 0
    for c in cert:
        for x, y in c:
            tot += 1
            if x * 2 > h:
                bets += 1
                wins += y
    out['P4'] = {'betShare': bets / tot, 'p': rate(wins, bets * h), 'bets': bets}
    # P4b: a wallet holding WALLET_BUDS certified buds bets with its best bud of the day
    days = len(cert[0])
    bets = wins = tot = 0
    for _ in range(400):
        grp = rng.sample(range(len(cert)), min(WALLET_BUDS, len(cert)))
        for d in range(days):
            i = max(grp, key=lambda j: cert[j][d][0])
            tot += 1
            if cert[i][d][0] * 2 > h:
                bets += 1
                wins += cert[i][d][1]
    out['P4b'] = {'betShare': bets / tot, 'p': rate(wins, bets * h)}
    # P4h (counterfactual mitigation): the track is HIDDEN at commit (drawn at
    # settle), so a bettor knows only its bud's average; bets iff the SELECT-half
    # mean over all days > 50%, scored on the EVAL half
    bets = [c for c in cert if sum(x for x, _ in c) * 2 > len(c) * h]
    out['P4h'] = {'betShare': len(bets) / len(cert),
                  'p': rate(sum(y for c in bets for _, y in c), sum(len(c) for c in bets) * h)}
    return out


def trial_models(arms, cfg, rng):
    KT, KTC, KP, KPC = cfg['KT'], cfg['KTC'], cfg['KP'], cfg['KPC']
    out = {}
    for a, rows in arms.items():
        if not rows or 't' not in rows[0]:
            continue
        kt, kp = (KT, KP) if a == 'CERT' else (KTC, KPC)
        w = sum(r['t'][0] + r['t'][1] for r in rows)
        bw = sum(r['t'][2] for r in rows)
        pw = sum(sum(r['t'][3]) + r['t'][0] + r['t'][1] for r in rows)
        npool = len(rows[0]['t'][3])
        out[a] = {'p': rate(w, len(rows) * kt), 'pBase': rate(bw, len(rows) * (kt // 2)),
                  'pPool': rate(pw, len(rows) * (npool * kp + kt)), 'buds': len(rows)}
        if a == 'CERT':
            out[a]['ci'] = boot_ci([(r['t'][0] + r['t'][1], kt) for r in rows], rng)
    if 'CERT' not in out:
        return out
    rows = arms['CERT']
    h = KT // 2
    best = max(rows, key=lambda r: r['t'][0])
    out['P3'] = {'tag': best['tag'], 'pSel': best['t'][0] / h, 'p': best['t'][1] / h}
    bets = [r for r in rows if r['t'][0] * 2 > h]
    out['P4'] = {'betShare': len(bets) / len(rows), 'p': rate(sum(r['t'][1] for r in bets), len(bets) * h), 'bets': len(bets)}
    # pool-drawn variant: per-bud mean over every draw (in-sample best: an upper estimate)
    def pool_mean(r):
        return (sum(r['t'][3]) + r['t'][0] + r['t'][1]) / (len(r['t'][3]) * KP + KT)
    pm = sorted(pool_mean(r) for r in rows)
    out['poolBest'] = pm[-1]
    out['poolOver50'] = sum(1 for m in pm if m > 0.5) / len(pm)
    return out


def mixed(p_by_arm):
    """P2: (p_mix, net per wager at all-max / all-min / skill-weighted stakes), units: R for max, BYTES for min."""
    arms = [a for a in MIX if a in p_by_arm and p_by_arm[a] == p_by_arm[a]]
    wt = sum(MIX[a] for a in arms)
    pm = sum(MIX[a] * p_by_arm[a] for a in arms) / wt
    allmax = sum(MIX[a] * net(p_by_arm[a]) for a in arms) / wt            # x R per wager
    allmin = allmax                                                       # x 1 BYTES per wager
    # skill-weighted: CERT stakes R, everyone else 1 BYTES (at R = R_EX), per wager in units of R
    skill = sum(MIX[a] * net(p_by_arm[a]) * (1 if a == 'CERT' else 1 / R_EX) for a in arms) / wt
    return pm, allmax, allmin, skill, sorted(set(MIX) - set(arms))


# ------------------------------------------------------------------ report
def denan(x):
    """JSON-safe: NaN -> null, tuples -> lists."""
    if isinstance(x, float):
        return None if x != x else x
    if isinstance(x, dict):
        return {k: denan(v) for k, v in x.items()}
    if isinstance(x, (list, tuple)):
        return [denan(v) for v in x]
    return x


def pct(x):
    return '—' if x != x else '%.1f%%' % (100 * x)


def r2(x):
    return '—' if x != x else '%+.3f' % x


def report(data, phase, ghosts, args):
    rng = random.Random(20261003)
    ph = data['phases'].get(phase)
    if not ph:
        sys.exit('no phase %r in the rates file' % phase)
    fail = []
    stale = []
    summary = {}
    print('# Ghost-wager house edge (%s phase)\n' % phase)
    print('Net burn per wager = S x (1 - 2p). Positive = BYTES burned (the house wins).')
    print('"x R" = per wager at max stake (S = R = the world\'s dailyReward); per %d bettors per day multiply by %d.\n'
          % (BETTORS, BETTORS))
    for w in sorted(ph):
        src = data['ghosts'].get(w)
        cur = (ghosts.get(w) or {}).get('source')
        if cur != src:
            stale.append('%s: rates measured vs %s, daily-ghosts.json now %s' % (w, src, cur))
        e = ph[w]
        dm = daily_models(e['arms'], e['cfg'], rng)
        pmix = mixed({a: dm[a]['p'] for a in dm if a in MIX})
        S = summary.setdefault(w, {})
        S['daily'] = {'ghost': src, 'p': {a: dm[a]['p'] for a in dm if a in MIX}, 'certCI': dm['CERT']['ci'],
                      'P1net': net(dm['CERT']['p']), 'P2': pmix[:4], 'P3': dm['P3'], 'P4': dm['P4'], 'P4b': dm['P4b'], 'P4h': dm['P4h'],
                      'budMeans': dm['budMeans']}
        print('## %s · ghost %s (%d certified buds, %d days)\n' % (w.upper(), src, dm['CERT']['buds'], len(e['cfg']['days'])))
        i0 = e['cfg'].get('i0')
        if i0:
            # 2026-10-03 mode: the §6 salt-0 table (S and G); gd mode: the lane's single-seed G (dailies-difficulty §7.9)
            print('I0 (salt-0 draw): ' + ', '.join('%s S %s / G %s' % (a, i0[a].get('S', '—'), i0[a].get('G')) for a in ('CERT', 'UNTR', 'OFF', 'BLANK') if a in i0))
        print()
        print('| wager | CERT p [95% CI] | P1 net xR | PART | UNTR | OFF | MEM | BLANK | P2 mix p | P2 net xR (all-max) | P2 net xR (CERT max, rest min) | P3 best bud p | P3 net xR | P4 bet share | P4 p | P4 net xR | P4b share / p | P4h share / p |')
        print('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|')
        ci = dm['CERT']['ci']
        g = lambda a: pct(dm[a]['p']) if a in dm else '—'
        print('| daily | %s [%s, %s] | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s (%s) | %s | %s | %s | %s | %s / %s | %s / %s |' % (
            pct(dm['CERT']['p']), pct(ci[0]), pct(ci[1]), r2(net(dm['CERT']['p'])), g('PART'), g('UNTR'), g('OFF'), g('MEM'), g('BLANK'),
            pct(pmix[0]), r2(pmix[1]), r2(pmix[3]), pct(dm['P3']['p']), dm['P3']['tag'], r2(net(dm['P3']['p'])),
            pct(dm['P4']['betShare']), pct(dm['P4']['p']), r2(net(dm['P4']['p'])), pct(dm['P4b']['betShare']), pct(dm['P4b']['p']),
            pct(dm['P4h']['betShare']), pct(dm['P4h']['p'])))
        tm = trial_models(e['arms'], e['cfg'], rng)
        if 'CERT' in tm:
            tp = {a: tm[a]['p'] for a in tm if a in MIX}
            tmix = mixed(tp)
            ci = tm['CERT']['ci']
            g2 = lambda a: pct(tm[a]['p']) if a in tm else '—'
            print('| trial track | %s [%s, %s] | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s (%s) | %s | %s | %s | %s | — |' % (
                pct(tm['CERT']['p']), pct(ci[0]), pct(ci[1]), r2(net(tm['CERT']['p'])), g2('PART'), g2('UNTR'), g2('OFF'), g2('MEM'), g2('BLANK'),
                pct(tmix[0]), r2(tmix[1]), r2(tmix[3]), pct(tm['P3']['p']), tm['P3']['tag'], r2(net(tm['P3']['p'])),
                pct(tm['P4']['betShare']), pct(tm['P4']['p']), r2(net(tm['P4']['p']))) + ' — |')
            print()
            print('Trial-track variants (CERT): base cfg (pre-2026-10-03: default ticks, rank 0 without a finish) %s; pool-drawn track %s '
                  '(best bud %s, %s of buds > 50%%).' % (pct(tm['CERT']['pBase']), pct(tm['CERT']['pPool']), pct(tm['poolBest']), pct(tm['poolOver50'])))
            S['trial'] = {'p': tp, 'certCI': ci, 'P1net': net(tm['CERT']['p']), 'P2': tmix[:4], 'P3': tm['P3'], 'P4': tm['P4'],
                          'pBase': tm['CERT']['pBase'], 'pPool': tm['CERT']['pPool'], 'poolBest': tm['poolBest']}
        bm = dm['budMeans']
        print()
        print('Daily per-bud mean (EVAL half): min %s, median %s, max %s; %s of certified buds beat the ghost > 50%% on average.'
              % (pct(bm['min']), pct(bm['median']), pct(bm['max']), pct(bm['over50'])))
        verdict = []
        for wager, p in (('daily', dm['CERT']['p']), ('trial', tm['CERT']['p'] if 'CERT' in tm else None)):
            if p is None:
                continue
            if p >= 0.5:
                verdict.append('%s: CERT p %s >= 50%% -> house LOSES to certified bettors: RE-PICK the ghost' % (wager, pct(p)))
                fail.append('%s %s' % (w, wager))
            else:
                verdict.append('%s: A1 PASS (net burn %s x S per wager)' % (wager, r2(net(p))))
            mm = dm if wager == 'daily' else tm
            warn = [k for k, x in (('best bud P3', mm['P3']['p']), ('selective P4', mm['P4']['p']), ('OFF arm', mm.get('OFF', {}).get('p', 0)))
                    if x == x and x >= 0.5]
            if warn:
                verdict.append('%s house LOSES to: %s' % (wager, ', '.join(warn)))
        if e['cfg'].get('draw'):
            # A5 (DRAW mode, s7): the track is hidden until settle; every selective
            # strategy that bets at all must still lose to the house on EVAL
            sel = [(k, dm[k]) for k in ('P4', 'P4b', 'P4h')]
            bad = [k for k, x in sel if x['betShare'] > 0 and x['p'] == x['p'] and x['p'] >= 0.5]
            ds = e['cfg'].get('drawStats') or {}
            verdict.append('A5 %s (selective bettors, track drawn at settle: %s)' % (
                'FAIL: house loses to ' + ', '.join(bad) if bad else 'PASS',
                ', '.join('%s bets %s, EVAL p %s' % (k, pct(x['betShare']), pct(x['p'])) for k, x in sel)))
            if ds:
                verdict.append('draws %d, fallbacks %d, distinct layouts %d' % (ds.get('draws', 0), ds.get('fallbacks', 0), ds.get('layouts', 0)))
            S['daily']['A5'] = {'pass': not bad, 'fail': bad}
            if bad:
                fail.append('%s A5' % w)
        print('\n**Verdict.** ' + '; '.join(verdict) + '\n')
    if stale:
        print('**STALE RATES** (re-run scripts/wager-rates.js on the current ghosts): ' + '; '.join(stale))
    if args.json:
        json.dump(denan({'phase': phase, 'fail': fail, 'stale': stale, 'worlds': summary}), open(args.json, 'w'), indent=1)
    if fail:
        print('**GATE FAIL** (A1: rational certified bettors win >= 50%%; A5: a selective bettor wins >= 50%%): %s' % ', '.join(fail))
    return 1 if (fail or stale) and not args.no_fail else 0


def report_means(means, args):
    fail = []
    print('# Ghost-wager house edge from summary rates (P1 / P2 only)\n')
    print('| world | wager | CERT p | P1 net xR | P2 mix p | P2 net xR (all-max) | P2 net xR (CERT max, rest min) | verdict |')
    print('|---|---|---|---|---|---|---|---|')
    for w in sorted(means):
        for wager, p in sorted(means[w].items()):
            pm = mixed(p)
            ok = p['CERT'] < 0.5
            if not ok:
                fail.append('%s %s' % (w, wager))
            print('| %s | %s | %s | %s | %s | %s | %s | %s |' % (w, wager, pct(p['CERT']), r2(net(p['CERT'])), pct(pm[0]), r2(pm[1]), r2(pm[3]),
                                                                 'PASS' if ok else 'FAIL: re-pick'))
            if pm[4]:
                print('|  |  | (missing arms, renormalized: %s) |  |  |  |  |  |' % ', '.join(pm[4]))
    return 1 if fail and not args.no_fail else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--rates', default=RATES)
    ap.add_argument('--ghosts', default=GHOSTS)
    ap.add_argument('--phase', default='held')
    ap.add_argument('--merge', nargs='+', help='per-world wager-rates.js outputs -> --rates (written)')
    ap.add_argument('--means', help='summary rates json (P1 / P2 only)')
    ap.add_argument('--json', help='write the summary here')
    ap.add_argument('--no-fail', action='store_true')
    args = ap.parse_args()
    if args.merge:
        paths = [p for g in args.merge for p in glob.glob(g)]
        json.dump(merge(paths), open(args.rates, 'w'), separators=(',', ':'))
        print('wrote', args.rates, 'from', len(paths), 'files')
        return 0
    if args.means:
        return report_means(json.load(open(args.means)), args)
    return report(json.load(open(args.rates)), args.phase, json.load(open(args.ghosts)), args)


if __name__ == '__main__':
    sys.exit(main())
