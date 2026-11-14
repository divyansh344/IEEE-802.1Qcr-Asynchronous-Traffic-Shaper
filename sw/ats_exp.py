"""Experiments E2..E8 of the plan (section 9.3). Works with ats_driver.ATS (board) or mock_ats.MockATS (PC test).

Every run: SOFT_RESET -> configure flows -> DMA burst with release times -> events -> check against
the golden model (ats_golden.analyze) -> CSV in <out>/ and a summary JSON per experiment.

    import ats_exp
    ats_exp.run_all(ats, ['E2', 'E3'], out='results')     # or ats_exp.e4(ats)
"""
import csv
import json
import os
import random
import time

from ats_golden import analyze, envelope_excess, pct, q16, e2f

CTRL = 0x0001030C          # ATS classes 2,3 | PACE_EN | OUT_SINK | EV_EN
NS_CLK = 10
LINK_1G = 8                # ns per byte
MAX_FRAMES = 1000


# ----------------------------------------------------------------------------- helpers
def mk(raw, spread=True, paced=True):
    """raw: list of (flow, cls, len, arrival_ns).  Sorts by arrival, enforces the minimum spacing the
    ingress needs (one frame at a time: B beats + ~80 ns scheduler/handshake), numbers the frames 1..N.
    Returns [(seq, flow, cls, len, arrival_ns)]."""
    raw = sorted(raw, key=lambda r: r[3]) if paced else list(raw)
    if len(raw) > MAX_FRAMES:
        raise ValueError('%d frames; at most %d per run' % (len(raw), MAX_FRAMES))
    out, prev = [], None
    for k, (f, c, L, a) in enumerate(raw):
        if paced:
            nb = (L + 7) // 8
            if spread and prev is not None:
                a = max(a, prev + nb * NS_CLK + 80)
            a = max(a, (nb - 1) * NS_CLK + 1000)       # release time must not be negative
            prev = a
        out.append((k + 1, f, c, L, a if paced else None))
    return out


def poisson(rng, flow, cls, rate_mbps, t_start, t_end, len_fn, mean_len, min_gap=1500):
    mean_gap = mean_len * 8000.0 / rate_mbps
    t, out = t_start, []
    while True:
        t += max(min_gap, rng.expovariate(1.0 / mean_gap))
        if t >= t_end:
            return out
        out.append((flow, cls, len_fn(), int(t)))


def summary_stats(vals):
    if not vals:
        return dict(n=0)
    return dict(n=len(vals), mean=sum(vals) / len(vals), min=min(vals), p50=pct(vals, 50),
                p99=pct(vals, 99), max=max(vals))


def write_csv(path, ev):
    with open(path, 'w', newline='') as fh:
        w = csv.writer(fh)
        w.writerow(['seq', 'flow', 'cls', 'len', 'plan', 'arr', 'elig', 'start', 'end', 'drop'])
        for e in ev:
            w.writerow([e['seq'], e['flow'], e['cls'], e['len'],
                        '' if e.get('plan') is None else e['plan'],
                        e['arr'], e['elig'], e['start'], e['end'], e['drop']])


def do_run(ats, out, name, frames, flows, ctrl=CTRL, link=LINK_1G, pace=True, timeout=10.0):
    """One run + golden check + CSV. Returns dict(name, events, report, ...)."""
    os.makedirs(out, exist_ok=True)
    t = time.time()
    ev = ats.run(frames, flows, ctrl=ctrl, link=link, pace=pace, timeout_s=timeout)
    ctrl_eff = ats.last.get('ctrl', ctrl)
    rep = analyze(ev, flows, ctrl_eff, link, expect_n=len(frames), counters=ats.last.get('counters'))
    write_csv(os.path.join(out, name + '.csv'), ev)
    if pace:
        dev = [abs(e['arr'] - e['plan']) for e in ev if e.get('plan') is not None]
        late = max(dev) if dev else 0
    else:
        late = None
    print('  %-24s %4d frames, %3d dropped, golden mismatches %d, %s%s' % (
        name, len(ev), rep['n_drop'], rep['mismatches'], 'CHECK PASS' if rep['ok'] else 'CHECK FAIL',
        '' if late is None else ', max |arrival - plan| %d ns' % late))
    for m in rep['errors'][:5]:
        print('      ' + m)
    for m in rep['warnings'][:3]:
        print('      warning: ' + m)
    return dict(name=name, events=ev, report=rep, max_arrival_dev_ns=late, wall_s=round(time.time() - t, 2))


def finish(out, tag, runs, metrics):
    """Write <out>/<tag>_summary.json. runs: list of do_run results, metrics: list of dicts (same order)."""
    items = []
    for r, m in zip(runs, metrics):
        d = dict(m)
        d['name'] = r['name']
        d['check_ok'] = r['report']['ok']
        d['mismatches'] = r['report']['mismatches']
        d['n_frames'] = r['report']['n']
        d['n_drop'] = r['report']['n_drop']
        d['violations'] = r['report']['violations']
        d['max_arrival_dev_ns'] = r['max_arrival_dev_ns']
        items.append(d)
    with open(os.path.join(out, tag + '_summary.json'), 'w') as fh:
        json.dump(items, fh, indent=1)
    ok = all(i['check_ok'] for i in items)
    print('%s: %s' % (tag, 'ALL CHECKS PASS' if ok else 'CHECK FAILURES'))
    return items


def sent(ev):
    return [e for e in ev if not e['drop']]


# ----------------------------------------------------------------------------- E2
def e2(ats, out='results'):
    """Shaping curve: flow 0, CIR 100 Mbit/s, burst of 50 x 1000 B; CBS 1500 and 3000 B."""
    print('E2: shaping curve')
    runs, mets = [], []
    for cbs in (1500, 3000):
        frames = mk([(0, 3, 1000, 50000 + k * 1400) for k in range(50)])
        flows = [(0, 100, cbs, 100000000, 0)]
        r = do_run(ats, out, 'E2_cbs%d' % cbs, frames, flows)
        ev = sorted(sent(r['events']), key=lambda e: e['elig'])
        gaps = [b['elig'] - a['elig'] for a, b in zip(ev, ev[1:])]
        expected_gap = (1000 * q16(100)) >> 16
        m = dict(cir=100, cbs=cbs, steady_gap_ns=pct(gaps[-30:], 50), expected_gap_ns=expected_gap,
                 burst_frames=sum(1 for e in ev if e['elig'] == e['arr']),
                 envelope_excess_bytes=envelope_excess(ev, 100, cbs))
        m['envelope_ok'] = m['envelope_excess_bytes'] <= 4
        r['report']['ok'] = r['report']['ok'] and m['envelope_ok']
        print('      steady gap %s ns (expected %d), frames sent at once %d, envelope excess %.1f B -> %s' % (
            m['steady_gap_ns'], expected_gap, m['burst_frames'], m['envelope_excess_bytes'],
            'OK' if m['envelope_ok'] else 'VIOLATED'))
        runs.append(r)
        mets.append(m)
    return finish(out, 'E2', runs, mets)


# ----------------------------------------------------------------------------- E3
def e3(ats, out='results'):
    """CIR / CBS sweep: measured long-term rate and burst size."""
    print('E3: CIR/CBS sweep')
    runs, mets = [], []
    for cir in (50, 100, 200, 500):
        for cbs in (1500, 3000, 6000):
            n = 60
            frames = mk([(0, 3, 1000, 50000 + k * 1400) for k in range(n)])
            flows = [(0, cir, cbs, 1000000000, 0)]
            r = do_run(ats, out, 'E3_cir%d_cbs%d' % (cir, cbs), frames, flows)
            ev = sorted(sent(r['events']), key=lambda e: e['elig'])
            a = len(ev) // 3
            span = ev[-1]['elig'] - ev[a]['elig']
            rate = sum(e['len'] for e in ev[a + 1:]) * 8000.0 / span          # Mbit/s
            m = dict(cir=cir, cbs=cbs, rate_mbps=rate, rate_err_pct=(rate - cir) * 100.0 / cir,
                     burst_frames=sum(1 for e in ev if e['elig'] == e['arr']),
                     burst_bytes=sum(e['len'] for e in ev if e['elig'] == e['arr']),
                     expected_burst_bytes=(cbs // 1000) * 1000,
                     envelope_excess_bytes=envelope_excess(ev, cir, cbs))
            m['rate_ok'] = abs(m['rate_err_pct']) < 0.1
            print('      CIR %3d CBS %4d: rate %.3f Mbit/s (%.4f %%), burst %d B (expect %d)' % (
                cir, cbs, rate, m['rate_err_pct'], m['burst_bytes'], m['expected_burst_bytes']))
            runs.append(r)
            mets.append(m)
    return finish(out, 'E3', runs, mets)


# ----------------------------------------------------------------------------- E4
def e4(ats, out='results'):
    """MaxResidenceTime sweep on random (Poisson) traffic, CIR 100 Mbit/s, CBS 3000 B:
    150 Mbit/s offered (sustained overload: >= 33 % must be dropped whatever MaxRes is) and
    90 Mbit/s offered (average below CIR: only bursts are dropped, strongly depends on MaxRes)."""
    print('E4: MaxResidenceTime sweep')
    runs, mets = [], []
    for offered in (150, 90):
        rng = random.Random(4)
        mean_gap = 1000 * 8000.0 / offered
        raw = poisson(rng, 0, 3, offered, 50000, 50000 + 900 * mean_gap, lambda: 1000, 1000,
                      min_gap=2000)[:800]
        for mr_us in (20, 50, 100, 200, 300, 500):
            frames = mk(raw)
            flows = [(0, 100, 3000, mr_us * 1000, 0)]
            name = ('E4_maxres%d' if offered == 150 else 'E4_off90_maxres%d') % mr_us
            r = do_run(ats, out, name, frames, flows, timeout=20.0)
            ev = r['events']
            held = [e['elig'] - e['arr'] for e in sent(ev)]
            m = dict(offered_mbps=offered, maxres_us=mr_us, drop_ratio=r['report']['n_drop'] / float(len(ev)),
                     max_held_ns=max(held), held_ok=max(held) <= mr_us * 1000)
            print('      offered %3d Mbit/s, MaxRes %3d us: drop ratio %.3f, max held of sent frames %.1f us' % (
                offered, mr_us, m['drop_ratio'], m['max_held_ns'] / 1000.0))
            runs.append(r)
            mets.append(m)
    return finish(out, 'E4', runs, mets)


# ----------------------------------------------------------------------------- E5
def e5(ats, out='results'):
    """Scheduler groups: 4 flows in one group / two groups / separate groups."""
    print('E5: scheduler groups')
    cls_of = {0: 3, 1: 3, 2: 2, 3: 2}
    t_first = {0: 100000, 1: 103000, 2: 200000, 3: 203000}     # flows 2,3 start later
    raw = [(f, cls_of[f], 1000, t_first[f] + 12000 * k) for f in range(4) for k in range(6)]
    runs, mets = [], []
    for name, groups in (('same', [0, 0, 0, 0]), ('mixed', [0, 1, 0, 1]), ('separate', [0, 1, 2, 3])):
        frames = mk(raw)
        flows = [(f, 100, 1500, 10000000, groups[f]) for f in range(4)]
        r = do_run(ats, out, 'E5_' + name, frames, flows)
        ev = sorted(r['events'], key=lambda e: e['arr'])
        mx_el, mx_st, over_el, over_st = -1, -1, 0, 0
        for e in ev:
            if e['elig'] < mx_el:
                over_el += 1            # eligible before a frame that arrived earlier
            if e['start'] < mx_st:
                over_st += 1            # transmitted before a frame that arrived earlier
            mx_el, mx_st = max(mx_el, e['elig']), max(mx_st, e['start'])
        held = {f: [e['elig'] - e['arr'] for e in ev if e['flow'] == f] for f in range(4)}
        m = dict(groups=groups, eligibility_overtakes=over_el, tx_overtakes=over_st,
                 mean_held_us={f: sum(v) / len(v) / 1000.0 for f, v in held.items()},
                 last_elig_us=max(e['elig'] for e in ev) / 1000.0)
        print('      groups %-10s eligibility overtakes %2d, tx overtakes %2d, last eligibility %.1f us' % (
            name, over_el, over_st, m['last_elig_us']))
        runs.append(r)
        mets.append(m)
    # one group = a frame can never become eligible before an earlier-arrived one
    ok = mets[0]['eligibility_overtakes'] == 0
    print('      same group -> no overtaking: %s' % ('OK' if ok else 'VIOLATED'))
    runs[0]['report']['ok'] = runs[0]['report']['ok'] and ok
    return finish(out, 'E5', runs, mets)


# ----------------------------------------------------------------------------- E6
def e6(ats, out='results'):
    """Mixed classes at high load: ATS class 3 and 2 + best-effort classes 1 and 0."""
    print('E6: mixed classes, high load')
    rng = random.Random(6)
    t1 = 5050000
    raw = (poisson(rng, 0, 3, 300, 50000, t1, lambda: 500, 500)
           + poisson(rng, 1, 2, 100, 50000, t1, lambda: 1000, 1000)
           + poisson(rng, 4, 1, 150, 50000, t1, lambda: rng.randint(64, 1500), 782)
           + poisson(rng, 5, 0, 350, 50000, t1, lambda: rng.randint(64, 1500), 782))
    frames = mk(raw)
    flows = [(0, 200, 3000, 300000, 0), (1, 100, 3000, 300000, 1)]
    r = do_run(ats, out, 'E6_mixed', frames, flows, timeout=20.0)
    ev = r['events']
    per_class = {}
    for c in range(4):
        s = sent([e for e in ev if e['cls'] == c])
        per_class[c] = dict(
            frames=len([e for e in ev if e['cls'] == c]),
            dropped=len([e for e in ev if e['cls'] == c and e['drop']]),
            latency_arr_to_start_ns=summary_stats([e['start'] - e['arr'] for e in s]),
            wait_after_eligible_ns=summary_stats([e['start'] - e['elig'] for e in s]),
            latency_arr_to_end_ns=summary_stats([e['end'] - e['arr'] for e in s]))
    unshaped_ok = all(e['elig'] == e['arr'] and not e['drop'] for e in ev if e['cls'] in (0, 1))
    link_load = sum(e['len'] for e in sent(ev)) * 8000.0 / (max(e['end'] for e in ev) - min(e['arr'] for e in ev))
    m = dict(per_class=per_class, best_effort_not_shaped=unshaped_ok, link_load_mbps=link_load)
    print('      offered frames %d, link load %.0f Mbit/s, best-effort frames unshaped: %s' % (
        len(ev), link_load, 'OK' if unshaped_ok else 'VIOLATED'))
    for c in (3, 2, 1, 0):
        pc = per_class[c]
        w = pc['wait_after_eligible_ns']
        print('      class %d: %3d frames (%d dropped), wait after eligible: mean %.2f us, p99 %.2f us' % (
            c, pc['frames'], pc['dropped'], w.get('mean', 0) / 1000.0, (w.get('p99') or 0) / 1000.0))
    r['report']['ok'] = r['report']['ok'] and unshaped_ok
    return finish(out, 'E6', [r], [m])


# ----------------------------------------------------------------------------- E7
def e7(ats, out='results', seeds=(1, 2, 5, 13), n_frames=1000):
    """Random traffic and random flow configuration; golden model must match 100 %."""
    print('E7: random traffic vs golden model')
    runs, mets = [], []
    for seed in seeds:
        rng = random.Random(1000 + seed)
        cls_of = {f: rng.choice([0, 1, 2, 3]) for f in range(16)}
        flows = []
        for f in range(16):
            if rng.random() < 0.15:
                continue                                    # never configured: not shaped
            flows.append((f, rng.choice([20, 50, 100, 200, 500]), rng.choice([1500, 3000, 6000]),
                          rng.choice([20000, 100000, 500000, 2000000]), rng.randrange(8)))
        raw, t = [], 50000.0
        for _ in range(n_frames):
            t += 2000 if rng.random() < 0.4 else rng.expovariate(1 / 12000.0)
            f = rng.randrange(4) if rng.random() < 0.6 else rng.randrange(16)   # a few heavy flows
            raw.append((f, cls_of[f], rng.randint(64, 1500), int(t)))
        frames = mk(raw)
        r = do_run(ats, out, 'E7_seed%d' % seed, frames, flows, timeout=30.0)
        ev = r['events']
        m = dict(seed=seed, configured_flows=len(flows), frames=len(ev), dropped=r['report']['n_drop'],
                 shaped_frames=sum(1 for e in ev if e['elig'] != e['arr']),
                 match_pct=100.0 * (len(ev) - r['report']['mismatches']) / max(1, len(ev)))
        print('      seed %d: %d flows configured, %d frames, %d dropped, %d held, match %.2f %%' % (
            seed, m['configured_flows'], m['frames'], m['dropped'], m['shaped_frames'], m['match_pct']))
        runs.append(r)
        mets.append(m)
    return finish(out, 'E7', runs, mets)


# ----------------------------------------------------------------------------- E8
def e8(ats, out='results'):
    """Processing latency and throughput: link model off, no pacer, back-to-back frames."""
    print('E8: latency / throughput, LINK = 0, no pacer')
    runs, mets = [], []
    ctrl = 0x0001020C
    for cls in (0, 3):
        for L in (64, 128, 256, 512, 1024, 1500):
            n = 200
            frames = mk([(0 if cls == 3 else 5, cls, L, 0)] * n, spread=False, paced=False)
            flows = [(0, 10000, 1000000, 10 ** 9, 0)] if cls == 3 else []
            r = do_run(ats, out, 'E8_cls%d_len%d' % (cls, L), frames, flows, ctrl=ctrl, link=0,
                       pace=False, timeout=10.0)
            ev = sorted(r['events'], key=lambda e: e['start'])
            lat = [e['start'] - e['arr'] for e in ev]
            in_span = max(e['arr'] for e in ev) - min(e['arr'] for e in ev)
            out_span = max(e['end'] for e in ev) - min(e['start'] for e in ev)
            m = dict(cls=cls, length=L, latency_min_ns=min(lat), latency_median_ns=pct(lat, 50),
                     ingress_gbps=(n - 1) * L * 8.0 / in_span, egress_gbps=n * L * 8.0 / out_span)
            print('      class %d len %4d: latency min %d / median %d ns, ingress %.2f, egress %.2f Gbit/s' % (
                cls, L, m['latency_min_ns'], m['latency_median_ns'], m['ingress_gbps'], m['egress_gbps']))
            runs.append(r)
            mets.append(m)
    return finish(out, 'E8', runs, mets)


EXPERIMENTS = dict(E2=e2, E3=e3, E4=e4, E5=e5, E6=e6, E7=e7, E8=e8)


def run_all(ats, which=None, out='results'):
    """Run the experiments in `which` (default all); returns {tag: summary list}."""
    res = {}
    for tag in (which or sorted(EXPERIMENTS)):
        res[tag] = EXPERIMENTS[tag](ats, out)
    ok = all(i['check_ok'] for items in res.values() for i in items)
    print('\nALL EXPERIMENTS: %s' % ('every golden/invariant check passed' if ok else 'SOME CHECKS FAILED'))
    return res
