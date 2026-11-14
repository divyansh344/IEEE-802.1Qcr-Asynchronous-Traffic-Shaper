"""ATS driver for the KR260 overlay (plan section 9.1). Runs under PYNQ on the board.

Usage in a notebook (folder /root/jupyter_notebooks/ats/):
    from pynq import Overlay
    from ats_driver import ATS
    ol  = Overlay('/root/jupyter_notebooks/ats/ats.bit')
    ats = ATS(ol.ats_axi_0, ol.axi_dma_0)
"""
import csv
import time
import numpy as np

try:                                   # not available on the PC (offline tests use mock_ats.py)
    from pynq import allocate
except ImportError:                    # pragma: no cover
    allocate = None

NS_CLK = 10          # 100 MHz fabric clock
MAX_EVENTS = 1000    # event FIFO holds 1024; stay below it (read-out happens after the run)

# register offsets
ID, CTRL, LINK, CMD = 0x00, 0x04, 0x08, 0x0C
CFG_FLOW, CFG_GROUP, CFG_NPB, CFG_E2F, CFG_MAXRES = 0x10, 0x14, 0x18, 0x20, 0x28
NOW, PACE_T0 = 0x40, 0x48
RX_CNT, TX_CNT, DROP_CNT, STATUS, EV_LEVEL, EV_LOST = 0x50, 0x54, 0x58, 0x5C, 0x60, 0x64
EV_INFO, EV_HDR0, EV_HDR1, EV_ARR, EV_ELIG, EV_TXS, EV_TXE, EV_POP = \
    0x80, 0x84, 0x8C, 0x94, 0x9C, 0xA4, 0xAC, 0xC0

CMD_COMMIT, CMD_PACE_START, CMD_EV_CLEAR, CMD_SOFT_RESET = 1, 2, 4, 0x80000000


def q16(cir_mbps):
    """ns per byte in Q16.16, rounded up (same as the testbench)."""
    return -(-8000 * 65536 // cir_mbps)


def e2f(cbs_bytes, q):
    """EmptyToFull duration in ns."""
    return (cbs_bytes * q) >> 16


class ATS:
    def __init__(self, ip, dma):
        self.ip, self.dma = ip, dma
        self.last = {}                       # info about the last run()

    # ---- register helpers
    def rd(self, off):
        return self.ip.read(off)

    def wr(self, off, val):
        self.ip.write(off, val & 0xFFFFFFFF)

    def w64(self, off, v):
        self.wr(off, v & 0xFFFFFFFF)
        self.wr(off + 4, v >> 32)

    def r64(self, off):                      # LO first (NOW latches HI on LO read)
        lo = self.rd(off)
        return lo | (self.rd(off + 4) << 32)

    # ---- configuration
    def flow(self, f, cir_mbps, cbs_bytes, maxres_ns, group):
        q = q16(cir_mbps) if cir_mbps else 0
        self.wr(CFG_FLOW, f)
        self.wr(CFG_GROUP, group)
        self.wr(CFG_NPB, q)
        self.w64(CFG_E2F, e2f(cbs_bytes, q))
        self.w64(CFG_MAXRES, maxres_ns)
        self.wr(CMD, CMD_COMMIT)

    def start_clean(self, ctrl=0x0001030C, link=8):
        """SOFT_RESET + EV_CLEAR + CTRL/LINK.
        ctrl 0x1030C = ATS classes 2,3 | PACE_EN | OUT_SINK | EV_EN."""
        self.wr(CMD, CMD_SOFT_RESET)
        time.sleep(0.001)
        self.wr(CMD, CMD_EV_CLEAR)
        self.wr(CTRL, ctrl)
        self.wr(LINK, link)

    def wait_now(self, ns):
        """Wait until the ns timer has passed `ns` (buckets full)."""
        while self.r64(NOW) < ns:
            time.sleep(0.0005)

    def counters(self):
        return dict(rx=self.rd(RX_CNT), tx=self.rd(TX_CNT), drop=self.rd(DROP_CNT),
                    lost=self.rd(EV_LOST))

    # ---- events (FIFO head, one per frame, in transmission order)
    def events(self, max_n=None):
        out = []
        while self.rd(EV_INFO) & 1:
            info = self.rd(EV_INFO)
            hdr0 = self.r64(EV_HDR0)
            out.append(dict(
                drop=(info >> 1) & 1, cls=(info >> 2) & 3, len=info >> 16,
                hdr0=hdr0, flow=(hdr0 >> 16) & 0xF,
                seq=(self.r64(EV_HDR1) >> 32) & 0xFFFF,
                arr=self.r64(EV_ARR), elig=self.r64(EV_ELIG),
                start=self.r64(EV_TXS), end=self.r64(EV_TXE)))
            self.wr(EV_POP, 1)
            if max_n and len(out) >= max_n:
                break
        return out

    def wait_events(self, n, timeout_s=2.0):
        t = time.time()
        while self.rd(EV_LEVEL) < n:
            if time.time() - t > timeout_s:
                raise TimeoutError('EV_LEVEL=%d, wanted %d (STATUS=0x%x, RX=%d TX=%d DROP=%d)' % (
                    self.rd(EV_LEVEL), n, self.rd(STATUS),
                    self.rd(RX_CNT), self.rd(TX_CNT), self.rd(DROP_CNT)))
            time.sleep(0.001)

    # ---- one experiment
    def run(self, frames, flows, ctrl=0x0001030C, link=8, fill_ns=None, timeout_s=5.0, pace=True):
        """frames: list of (seq, flow, cls, len, arrival_ns).  flows: list of
        (flow, cir_mbps, cbs_bytes, maxres_ns, group).  Returns the events (transmission order)
        with times relative to t0 (= PACE_START).  pace=False: no release times (frames are
        pushed as fast as the DMA goes, arrival_ns is ignored; used by E8).
        Extra info (t0, counters, planned arrival) is left in self.last."""
        frames = list(frames)
        if len(frames) > MAX_EVENTS:
            raise ValueError('at most %d frames per run (event FIFO)' % MAX_EVENTS)
        if pace:
            frames.sort(key=lambda f: f[4])
            ctrl |= (1 << 8)
        else:
            ctrl &= ~(1 << 8)
        if fill_ns is None:      # every bucket must be able to be full: NOW >= max CBS/CIR
            fill_ns = 20000 + max([e2f(f[2], q16(f[1])) for f in flows if f[1]] or [0])

        self.start_clean(ctrl, link)
        for f in flows:
            self.flow(*f)
        self.wait_now(fill_ns)
        data = build(frames, pace)
        buf = allocate(shape=(len(data),), dtype=np.uint64)
        buf[:] = data
        buf.flush()
        self.dma.sendchannel.transfer(buf)           # frames wait at the pacer
        if pace:
            self.wr(CMD, CMD_PACE_START)             # time 0
        self.wait_events(len(frames), timeout_s)     # (raises with diagnostics on timeout)
        t0 = self.r64(PACE_T0)
        cnt = self.counters()
        ev = self.events()
        t = time.time()
        while not self.dma.sendchannel.idle and time.time() - t < 1.0:
            time.sleep(0.001)
        buf.freebuffer()
        plan = {f[0]: (f[4] if pace else None) for f in frames}
        for e in ev:
            for k in ('arr', 'elig', 'start', 'end'):
                e[k] -= t0
            e['plan'] = plan.get(e['seq'])
        if cnt['lost']:
            print('WARNING: EV_LOST =', cnt['lost'])
        self.last = dict(t0=t0, counters=cnt, ctrl=ctrl, link=link)
        return ev


def build(frames, pace=True):
    """frames: list of (seq, flow, cls, length, arrival_ns or None) -> uint64 array (test header, plan 2.2)."""
    words = []
    for seq, fl, c, L, arr in frames:
        nb = (L + 7) // 8
        rel = 0 if (arr is None or not pace) else arr - (nb - 1) * NS_CLK
        if rel < 0:
            raise ValueError('frame %d: arrival %d ns too early (release time < 0)' % (seq, arr))
        w = np.empty(nb, dtype=np.uint64)
        w[0] = np.uint64(L | (fl << 16) | (c << 24) | (rel << 32))
        w[1:] = (np.uint64(0xA5A5) << np.uint64(48)) | (np.uint64(seq) << np.uint64(32)) \
            | np.arange(1, nb, dtype=np.uint64)
        words.append(w)
    return np.concatenate(words)


def save_csv(path, ev, frames=None):
    flow_of = {s: (f, c) for s, f, c, _, _ in frames} if frames else {}
    with open(path, 'w', newline='') as fh:
        w = csv.writer(fh)
        w.writerow(['seq', 'flow', 'cls', 'len', 'arr', 'elig', 'start', 'end', 'drop'])
        for e in ev:
            w.writerow([e['seq'], flow_of.get(e['seq'], ('', ''))[0], e['cls'], e['len'],
                        e['arr'], e['elig'], e['start'], e['end'], e['drop']])
