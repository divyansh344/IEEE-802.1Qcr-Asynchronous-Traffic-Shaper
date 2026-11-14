"""Offline self-test of the experiment scripts + the checker (no board needed):
    python test_offline.py [out_dir]
Uses mock_ats.MockATS; the numbers are not results. It verifies that the scripts run, that the golden
model equals an independent implementation of the hardware initial state, and that the checker
really detects errors (negative tests)."""
import sys
import ats_exp
from ats_golden import analyze
from mock_ats import MockATS


def main(out):
    res = ats_exp.run_all(MockATS(), None, out)
    ok = all(i['check_ok'] for items in res.values() for i in items)

    print('\n--- negative tests: the checker must catch injected errors ---')
    flows = [(0, 100, 1500, 1000000, 0), (1, 100, 1500, 1000000, 0)]
    raw = [(f, 3 if f == 0 else 2, 1000, 50000 + k * 3000 + f * 700) for f in (0, 1) for k in range(8)]
    raw += [(5, 0, 800, 50000 + k * 9000) for k in range(8)]
    frames = ats_exp.mk(raw)
    for fault, expect in (('elig', 'golden_mismatch'), ('prio', 'priority'), ('link', 'link_overlap')):
        m = MockATS()
        m.fault = fault
        ev = m.run(frames, flows)
        rep = analyze(ev, flows, m.last['ctrl'], 8, len(frames), m.last['counters'])
        caught = expect in rep['violations']
        print('  fault %-5s -> %-16s %s' % (fault, expect, 'caught' if caught else 'NOT CAUGHT'))
        ok = ok and caught
    m = MockATS()
    ev = m.run(frames, flows)
    rep = analyze(ev, flows, m.last['ctrl'], 8, len(frames), m.last['counters'])
    print('  no fault   -> clean              %s' % ('ok' if rep['ok'] else 'FALSE ALARM ' + str(rep['errors'])))
    ok = ok and rep['ok']
    print('\nOFFLINE SELF-TEST:', 'PASS' if ok else 'FAIL')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else 'results_mock'))

