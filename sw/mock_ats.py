"""Offline stand-in for the KR260 hardware (same interface as ats_driver.ATS.run).

It is a small event-driven model of the pipeline: ingress (one frame at a time, pacer release time),
the 802.1Qcr scheduler with the *hardware* initial state (BucketEmptyTime = now - EmptyToFull at
configuration, saturated at 0), per-class FIFOs, strict priority, the 1 Gbit/s link model and the
event record. It is only used to test the experiment scripts / the checker on the PC, so the numbers
it produces are NOT results. (Ingress back-pressure from full FIFOs is not modelled.)
"""
NS = 10


def _up(t):                       # round up to the 10 ns clock grid
    return -(-t // NS) * NS


class MockATS:
    def __init__(self, seed=0):
        self.last = {}
        self.fault = None         # set to 'elig' / 'prio' / 'link' to inject an error (negative tests)

    def counters(self):
        return self.last['counters']

    def run(self, frames, flows, ctrl=0x0001030C, link=8, fill_ns=None, timeout_s=5.0, pace=True):
        frames = list(frames)
        if len(frames) > 1000:
            raise ValueError('at most 1000 frames per run')
        if pace:
            frames.sort(key=lambda f: f[4])
            ctrl |= 1 << 8
        else:
            ctrl &= ~(1 << 8)
        ats_en = ctrl & 0xF

        # ---- configuration (time of the configuration = a few us after soft reset)
        cfg_now = 20000
        P = {}
        for f, cir, cbs, maxres, group in flows:
            q = -(-8000 * 65536 // cir) if cir else 0
            e2f = (cbs * q) >> 16
            P[f] = dict(q=q, e2f=e2f, maxres=maxres, group=group, on=q != 0,
                        bet=max(cfg_now - e2f, 0))
        if fill_ns is None:
            fill_ns = 20000 + max([p['e2f'] for p in P.values()] or [0])
        t0 = _up(max(fill_ns, cfg_now) + 1000)          # PACE_START
        gel = {}

        # ---- ingress + scheduler (one frame at a time, in buffer order)
        ing_free = t0
        recs = []
        for seq, fl, cls, L, plan in frames:
            nb = (L + 7) // 8
            rel = t0 + (plan - (nb - 1) * NS) if pace else t0
            first = _up(max(rel, ing_free))
            arr = first + (nb - 1) * NS
            p = P.get(fl)
            shaped = bool((ats_en >> cls) & 1) and p is not None and p['on']
            ing_free = arr + (70 if shaped else 20)
            drop, elig = 0, arr
            if shaped:
                lenrec = (L * p['q']) >> 16
                sched = p['bet'] + lenrec
                full = p['bet'] + p['e2f']
                elig = max(arr, gel.get(p['group'], 0), sched)
                if elig - arr <= p['maxres']:
                    gel[p['group']] = elig
                    p['bet'] = sched if elig < full else sched + elig - full
                else:
                    drop = 1
            if self.fault == 'elig' and seq == 3 and not drop:
                elig += 1000
            recs.append(dict(seq=seq, flow=fl, cls=cls, len=L, nb=nb, plan=plan if pace else None,
                             arr=arr, elig=elig, drop=drop, vis=arr + 90))

        # ---- transmission selection
        queues = {c: [r for r in recs if r['cls'] == c] for c in range(4)}
        left = len(recs)
        t = min([r['vis'] for r in recs] or [0])
        link_free, data_free = 0, 0
        out = []
        while left:
            t = _up(max(t, data_free))

            def rdy(r):
                return r['vis'] if r['drop'] else max(r['vis'], r['elig'])
            ready = [c for c in range(3, -1, -1) if queues[c] and rdy(queues[c][0]) <= t]
            if self.fault == 'prio':
                ready = ready[::-1]
            if not ready:
                t = _up(min(rdy(q[0]) for q in queues.values() if q))
                continue
            c = ready[0]
            h = queues[c][0]
            if not h['drop'] and t < link_free:
                later = [rdy(q[0]) for k, q in queues.items() if q and rdy(q[0]) > t]
                t = _up(min([link_free] + later))
                continue
            start = t + NS
            data_free = start + h['nb'] * NS
            last = start + (h['nb'] - 1) * NS
            if link and not h['drop']:
                end = start + h['len'] * link
                link_free = end
                if self.fault == 'link':
                    link_free = start
            else:
                end = last
            queues[c].pop(0)
            left -= 1
            out.append(dict(h, start=start, end=end))
            t = data_free

        n_drop = sum(r['drop'] for r in out)
        self.last = dict(t0=t0, ctrl=ctrl, link=link,
                         counters=dict(rx=len(out), tx=len(out) - n_drop, drop=n_drop, lost=0))
        ev = []
        for r in out:
            ev.append(dict(seq=r['seq'], flow=r['flow'], cls=r['cls'], len=r['len'], drop=r['drop'],
                           hdr0=0, plan=r['plan'], arr=r['arr'] - t0, elig=r['elig'] - t0,
                           start=r['start'] - t0, end=r['end'] - t0))
        return ev

