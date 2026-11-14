"""Golden model and result checks for the ATS hardware (pure Python, no PYNQ needed).

golden()  : the 802.1Qcr algorithm with the same integer arithmetic as ats_scheduler.v.
analyze() : compares a list of hardware events with the golden model and checks the invariants
            (eligibility/drop exact, tx start >= eligibility, FIFO order per class, strict priority,
            link model, MaxResidenceTime, counters).

Event dict keys (times in ns, all relative to the same origin):
    seq, flow, cls, len, drop, arr, elig, start, end
Flow tuple: (flow, cir_mbps, cbs_bytes, maxres_ns, group)   (same as ATS.flow()).
"""
import bisect

PRIO_MARGIN_NS = 150      # pipeline delay allowance for the strict-priority check
NEG_INF = -(1 << 62)


def q16(cir_mbps):
    return -(-8000 * 65536 // cir_mbps)


def e2f(cbs_bytes, q):
    return (cbs_bytes * q) >> 16


def flow_params(flows):
    """flows -> {flow: dict(q, e2f, maxres, group, on)}  (a later entry replaces an earlier one)."""
    P = {}
    for f, cir, cbs, maxres, group in flows:
        q = q16(cir) if cir else 0
        P[f] = dict(q=q, e2f=e2f(cbs, q), maxres=maxres, group=group, on=(q != 0))
    return P


def golden(frames, flows, ats_en=0xC):
    """Process the frames in arrival order. frames: dicts with seq, flow, cls, len, arr.
    Returns ({seq: (drop, elig)}, [warnings]).

    Every bucket is full at its first shaped frame (BucketEmptyTime = arr - EmptyToFull): this is
    equivalent to the hardware's 'bucket full at configuration time' as long as the first frame of a
    flow is not longer than the bucket (a warning is returned otherwise)."""
    P = flow_params(flows)
    bet, gel = {}, {}
    out, warn = {}, []
    for fr in sorted(frames, key=lambda x: x['arr']):
        f, c, L, arr = fr['flow'], fr['cls'], fr['len'], fr['arr']
        p = P.get(f)
        if not ((ats_en >> c) & 1) or p is None or not p['on']:
            out[fr['seq']] = (0, arr)            # not shaped: eligible at arrival, no state change
            continue
        lenrec = (L * p['q']) >> 16
        if f not in bet:
            bet[f] = arr - p['e2f']
            if lenrec > p['e2f']:
                warn.append('flow %d: first frame (%d B) is longer than CBS; golden start state '
                            'may differ from the hardware' % (f, L))
        g = p['group']
        sched = bet[f] + lenrec
        full = bet[f] + p['e2f']
        elig = max(arr, gel.get(g, NEG_INF), sched)
        if elig - arr <= p['maxres']:
            gel[g] = elig
            bet[f] = sched if elig < full else sched + elig - full
            out[fr['seq']] = (0, elig)
        else:
            out[fr['seq']] = (1, elig)           # dropped, state unchanged
    return out, warn


def pct(vals, p):
    s = sorted(vals)
    if not s:
        return None
    return s[min(len(s) - 1, int(round(p / 100.0 * (len(s) - 1))))]


def analyze(ev, flows, ctrl=0x0001030C, link=8, expect_n=None, counters=None):
    """Check hardware events. Returns dict(ok, n, n_drop, mismatches, violations, errors, warnings)."""
    ats_en = ctrl & 0xF
    P = flow_params(flows)
    rep = dict(ok=True, n=len(ev), n_drop=0, mismatches=0, violations={}, errors=[], warnings=[])
    viol = rep['violations']

    def bad(kind, msg):
        viol[kind] = viol.get(kind, 0) + 1
        if viol[kind] <= 3:
            rep['errors'].append('%s: %s' % (kind, msg))

    if expect_n is not None and len(ev) != expect_n:
        bad('event_count', '%d events, expected %d' % (len(ev), expect_n))
    seqs = [e['seq'] for e in ev]
    if len(set(seqs)) != len(seqs):
        bad('duplicate_seq', 'a frame has more than one event')

    g, warn = golden(ev, flows, ats_en)
    rep['warnings'] += warn
    rep['n_drop'] = sum(d for d, _ in g.values())

    def shaped(e):
        p = P.get(e['flow'])
        return bool((ats_en >> e['cls']) & 1) and p is not None and p['on']

    for e in ev:
        d, el = g[e['seq']]
        if e['drop'] != d or e['elig'] != el:
            rep['mismatches'] += 1
            bad('golden_mismatch', 'seq %d: hw drop=%d elig=%d, golden drop=%d elig=%d' % (
                e['seq'], e['drop'], e['elig'], d, el))
        if not e['drop']:
            if e['start'] < e['elig']:
                bad('start_before_elig', 'seq %d: start %d < elig %d' % (e['seq'], e['start'], e['elig']))
            if link and e['end'] != e['start'] + e['len'] * link:
                bad('link_end', 'seq %d: end %d != start + len*%d' % (e['seq'], e['end'], link))
            if shaped(e) and e['elig'] - e['arr'] > P[e['flow']]['maxres']:
                bad('max_residence', 'seq %d held %d ns > %d' % (
                    e['seq'], e['elig'] - e['arr'], P[e['flow']]['maxres']))
        if e['start'] < e['arr']:
            bad('start_before_arrival', 'seq %d' % e['seq'])

    # events are in transmission order
    for a, b in zip(ev, ev[1:]):
        if b['start'] < a['start']:
            bad('event_order', 'seq %d starts before seq %d' % (b['seq'], a['seq']))

    # FIFO within a class
    for c in range(4):
        lst = sorted([e for e in ev if e['cls'] == c], key=lambda e: e['arr'])
        for a, b in zip(lst, lst[1:]):
            if b['start'] < a['start']:
                bad('class_fifo', 'class %d: seq %d overtook seq %d' % (c, b['seq'], a['seq']))

    # the modelled link is never used by two frames at once
    if link:
        sent = [e for e in ev if not e['drop']]
        for a, b in zip(sent, sent[1:]):
            if b['start'] < a['end']:
                bad('link_overlap', 'seq %d starts at %d, link busy until %d' % (b['seq'], b['start'], a['end']))

    # strict priority: a higher class that is ready and at the head must not wait behind a lower class
    by_cls = {c: sorted([e for e in ev if e['cls'] == c], key=lambda e: e['start']) for c in range(4)}
    starts = {c: [e['start'] for e in lst] for c, lst in by_cls.items()}
    for x in ev:
        for c in range(x['cls'] + 1, 4):
            lst = by_cls[c]
            i = bisect.bisect_right(starts[c], x['start'])
            if i >= len(lst):
                continue
            y = lst[i]
            ready = (y['arr'] if y['drop'] else max(y['elig'], y['arr'])) + PRIO_MARGIN_NS
            if ready > x['start']:
                continue
            if i > 0:
                z = lst[i - 1]
                if z['start'] + ((z['len'] + 7) // 8) * 10 + 50 > x['start']:
                    continue                        # y was not yet the head of its class
            bad('priority', 'class %d seq %d ready since %d but class %d seq %d started at %d' % (
                c, y['seq'], ready, x['cls'], x['seq'], x['start']))

    if counters is not None:
        n_tx = len(ev) - rep['n_drop']
        if counters['rx'] != len(ev) or counters['drop'] != rep['n_drop'] or counters['tx'] != n_tx:
            bad('counters', 'RX/TX/DROP = %d/%d/%d, expected %d/%d/%d' % (
                counters['rx'], counters['tx'], counters['drop'], len(ev), n_tx, rep['n_drop']))
        if counters.get('lost'):
            bad('ev_lost', 'EV_LOST = %d' % counters['lost'])

    rep['ok'] = not viol
    return rep


def envelope_excess(ev, cir_mbps, cbs_bytes):
    """Token-bucket envelope of the eligibility times of one flow:
    for all i <= j:  sum(len[i..j]) <= CBS + rate * (elig_j - elig_i).
    Returns the largest excess in bytes (<= 0 means the envelope holds, small positive = rounding)."""
    sent = sorted([e for e in ev if not e['drop']], key=lambda e: e['elig'])
    rate = cir_mbps / 8000.0                   # bytes per ns
    worst = -1e18
    for i in range(len(sent)):
        tot = 0
        for j in range(i, len(sent)):
            tot += sent[j]['len']
            worst = max(worst, tot - cbs_bytes - rate * (sent[j]['elig'] - sent[i]['elig']))
    return worst

