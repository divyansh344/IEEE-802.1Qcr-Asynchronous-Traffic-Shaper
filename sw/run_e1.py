"""E1: the Phase 1 scenario (22 frames) on the KR260 -- must equal the simulation table (plan 2.3).
Run in a notebook cell:  %run run_e1.py    (or import and call main(ol))
"""
from pynq import Overlay
from ats_driver import ATS, save_csv

# (seq, flow, cls, len, arrival_ns, expect_drop, expect_elig_ns, phase1_tx_start_ns)
SCENARIO = [
    ( 1,  0, 3, 1000,  100000, 0,  100000,  100000),
    ( 2,  0, 3, 1000,  108000, 0,  140000,  140000),
    ( 3,  0, 3, 1000,  116000, 0,  220000,  220000),
    ( 4,  0, 3, 1000,  124000, 0,  300000,  300000),
    ( 5,  1, 0, 1000,  132000, 0,  132000,  132000),
    ( 6,  4, 2, 1000,  400000, 0,  400000,  400000),
    ( 7,  4, 2, 1000,  408000, 0,  440000,  440000),
    ( 8,  5, 2, 1000,  416000, 0,  440000,  448000),
    ( 9,  7, 3, 1000,  600000, 0,  600000,  600000),
    (10,  7, 3, 1000,  608000, 0,  640000,  640000),
    (11,  7, 3, 1000,  616000, 1,       0,       0),
    (12,  7, 3, 1000,  624000, 1,       0,       0),
    (13,  7, 3, 1000,  700000, 0,  720000,  720000),
    (14,  9, 0, 1500,  800000, 0,  800000,  800000),
    (15,  9, 0, 1500,  802000, 0,  802000,  832000),
    (16, 10, 1, 1000,  804000, 0,  804000,  824000),
    (17,  8, 3, 1500,  806000, 0,  806000,  812000),
    (18,  0, 3,  500, 1000000, 0, 1000000, 1000000),
    (19,  0, 3,  500, 1004000, 0, 1004000, 1004000),
    (20,  0, 3,  500, 1008000, 0, 1008000, 1008000),
    (21,  0, 3,  500, 1012000, 0, 1040000, 1040000),
    (22,  0, 3,  500, 1016000, 0, 1080000, 1080000),
]
FLOWS = [  # (flow, CIR Mbit/s, CBS bytes, MaxResidenceTime ns, group)
    (0, 100, 1500, 1000000, 0),
    (4, 100, 1500, 1000000, 2),
    (5, 100, 1500, 1000000, 2),
    (7, 100, 1500,   50000, 4),
    (8, 200, 1500, 1000000, 5),
]


def main(ol):
    ats = ATS(ol.ats_axi_0, ol.axi_dma_0)
    frames = [(s, f, c, L, a) for s, f, c, L, a, *_ in SCENARIO]
    ev = ats.run(frames, FLOWS)
    exp = {s: (d, el, tx) for s, _, _, _, _, d, el, tx in SCENARIO}
    flow = {s: f for s, f, *_ in SCENARIO}
    bad = 0
    print(' id flow cls  len |  arrival   eligible     held | tx start    tx end | check')
    for e in ev:
        s = e['seq']
        d, el, tx = exp[s]
        if e['drop']:
            ok = (d == 1)
            print('%3d %3d %3d %5d | %9.3f  (%9.3f)        - |   -- dropped --     | %s' %
                  (s, flow[s], e['cls'], e['len'], e['arr'] / 1e3, e['elig'] / 1e3, 'PASS' if ok else 'FAIL'))
        else:
            ok = (d == 0 and e['elig'] == el and tx <= e['start'] <= tx + 300)
            print('%3d %3d %3d %5d | %9.3f  %9.3f %8.3f | %9.3f %9.3f | %s' %
                  (s, flow[s], e['cls'], e['len'], e['arr'] / 1e3, e['elig'] / 1e3,
                   (e['elig'] - e['arr']) / 1e3, e['start'] / 1e3, e['end'] / 1e3, 'PASS' if ok else 'FAIL'))
        bad += (not ok)
    print('counters: RX', ats.rd(0x50), 'TX', ats.rd(0x54), 'DROP', ats.rd(0x58),
          '(expect 22 / 20 / 2)   events:', len(ev), '(expect 22)')
    print('E1 RESULT:', 'ALL PASS' if bad == 0 and len(ev) == 22 else '%d MISMATCHES' % bad)
    save_csv('e1_hw.csv', ev, frames)
    return ev


if __name__ == '__main__':
    main(Overlay('/root/jupyter_notebooks/ats/ats.bit'))

