"""End-to-end AXI-Stream datapath verification via AXI DMA S2MM (plan section 9.6, OUT_SINK = 0).

In E1..E8, OUT_SINK = 1 is used so S2MM back-pressure cannot perturb egress timing.
This script turns OUT_SINK = 0 so frames physically exit ats_axi_0 on m_axis, traverse
axi_dma_0 S2MM into PS DDR memory, and are verified byte-for-byte in Python:

  T1: Payload integrity across frame sizes (64, 128, 256, 512, 1000, 1504 B) sent in one
      MM2S burst and received frame-by-frame on S2MM (each output frame ends with tlast).
  T2: Shaping + MaxResidenceTime drop + strict-priority overtaking on the real S2MM path:
      6 frames sent (2 accepted -> 2 dropped by MaxRes -> 1 unshaped class 0 that overtakes
      held class 3 -> 1 accepted after idle). Checks that S2MM receives the 4 surviving
      frames in the exact shaped order [1, 5, 2, 6] with bit-exact payloads, and that
      dropped frames [3, 4] never appear on m_axis.

Run in a Jupyter notebook on the KR260:
    from pynq import Overlay
    import run_s2mm
    ol = Overlay('/root/jupyter_notebooks/ats/ats.bit')
    run_s2mm.main(ol)
"""
import time
import numpy as np
from pynq import Overlay, allocate
from ats_driver import (
    ATS, build, CTRL, LINK, CMD, RX_CNT, TX_CNT, DROP_CNT,
    CMD_SOFT_RESET, CMD_EV_CLEAR, CMD_PACE_START
)


def expected_words(seq, fl, cls, L, arr=None, pace=True):
    """Return the exact uint64 array that build() creates for a single frame."""
    return build([(seq, fl, cls, L, arr)], pace=pace)


def recv_one_frame(dma, n_words, timeout_s=2.0):
    """Receive one frame of `n_words` uint64 beats from S2MM."""
    rxbuf = allocate(shape=(n_words,), dtype=np.uint64)
    rxbuf[:] = 0
    rxbuf.flush()
    dma.recvchannel.transfer(rxbuf)
    t = time.time()
    while not dma.recvchannel.idle:
        if time.time() - t > timeout_s:
            rxbuf.freebuffer()
            raise TimeoutError('S2MM timeout waiting for %d words' % n_words)
        time.sleep(0.0005)
    rxbuf.invalidate()
    out = np.array(rxbuf, dtype=np.uint64, copy=True)
    rxbuf.freebuffer()
    return out


def test_t1_payload_sizes(ats):
    print('--- S2MM T1: end-to-end payload integrity across frame sizes (OUT_SINK=0, LINK=0) ---')
    lengths = [64, 128, 256, 512, 1000, 1504]
    frames = [(i + 1, 1, 0, L, None) for i, L in enumerate(lengths)]

    # CTRL: ATS classes 2,3 (0xC) | PACE_EN=0 | OUT_SINK=0 | EV_EN=1 -> 0x0001000C
    ats.start_clean(ctrl=0x0001000C, link=0)
    tx_data = build(frames, pace=False)
    txbuf = allocate(shape=(len(tx_data),), dtype=np.uint64)
    txbuf[:] = tx_data
    txbuf.flush()

    # Start MM2S for the whole 6-frame buffer; each frame stalls at m_axis until S2MM pulls it
    ats.dma.sendchannel.transfer(txbuf)

    bad = 0
    for seq, fl, cls, L, _ in frames:
        nb = (L + 7) // 8
        got = recv_one_frame(ats.dma, nb)
        exp = expected_words(seq, fl, cls, L, pace=False)
        ok = np.array_equal(got, exp)
        rx_seq = int((got[1] >> np.uint64(32)) & np.uint64(0xFFFF))
        rx_len = int(got[0] & np.uint64(0xFFFF))
        print('  frame %d: len=%4d B (%3d beats) -> S2MM seq=%d hdr_len=%4d payload=%s' % (
            seq, L, nb, rx_seq, rx_len, 'MATCH' if ok else 'MISMATCH'))
        if not ok:
            bad += 1

    ats.dma.sendchannel.wait()
    txbuf.freebuffer()
    ats.wait_events(len(frames))
    ev = ats.events()
    cnt = ats.counters()
    print('  counters: RX=%d TX=%d DROP=%d (expect %d/%d/0), events=%d' % (
        cnt['rx'], cnt['tx'], cnt['drop'], len(frames), len(frames), len(ev)))
    ok_all = (bad == 0 and cnt['rx'] == len(frames) and cnt['tx'] == len(frames) and cnt['drop'] == 0)
    print('  S2MM T1:', 'PASS' if ok_all else 'FAIL')
    return ok_all


def test_t2_shaped_and_dropped(ats):
    print('\n--- S2MM T2: shaping, MaxResidenceTime drop & strict priority on S2MM (OUT_SINK=0) ---')
    # Flow 0 (class 2, ATS): CIR=100 Mbit/s, CBS=1500 B, MaxRes=50 us, Group 0
    #   Frame 1 (1000 B @ 100 us): elig 100 us (held 0 us)   -> latches m_axis first (SENT 1st)
    #   Frame 2 (1000 B @ 108 us): elig 140 us (held 32 us)  -> SENT 3rd (after Class 3 Frame 6)
    #   Frame 3 (1000 B @ 116 us): elig 220 us (held 104 us > 50 us) -> DROPPED (drained internally)
    #   Frame 4 (1000 B @ 124 us): elig 220 us (held 96 us  > 50 us) -> DROPPED (drained internally)
    #   Frame 5 (1000 B @ 210 us): elig 220 us (held 10 us)  -> SENT 4th (proves drops used no tokens)
    # Flow 8 (class 3, ATS): CIR=200 Mbit/s, CBS=1500 B, MaxRes=1000 us, Group 5
    #   Frame 6 (1000 B @ 150 us): elig 150 us (held 0 us)   -> SENT 2nd (Class 3 > Class 2 priority)
    frames = [
        (1, 0, 2, 1000, 100000),
        (2, 0, 2, 1000, 108000),
        (3, 0, 2, 1000, 116000),
        (4, 0, 2, 1000, 124000),
        (6, 8, 3, 1000, 150000),
        (5, 0, 2, 1000, 210000),
    ]
    expected_tx_order = [1, 6, 2, 5]
    by_seq = {f[0]: f for f in frames}

    # CTRL: ATS classes 2,3 (0xC) | PACE_EN=1 (1<<8) | OUT_SINK=0 | EV_EN=1 (1<<16) -> 0x0001010C
    ats.start_clean(ctrl=0x0001010C, link=0)
    ats.flow(0, 100, 1500,   50000, 0)
    ats.flow(8, 200, 1500, 1000000, 5)
    ats.wait_now(140000)

    tx_data = build(frames, pace=True)
    txbuf = allocate(shape=(len(tx_data),), dtype=np.uint64)
    txbuf[:] = tx_data
    txbuf.flush()

    ats.dma.sendchannel.transfer(txbuf)
    ats.wr(CMD, CMD_PACE_START)
    # Wait ~300 us so all 6 frames have been paced, scheduled, and queued/drained in the FIFOs
    time.sleep(0.002)

    bad = 0
    rx_order = []
    for exp_seq in expected_tx_order:
        seq, fl, cls, L, arr = by_seq[exp_seq]
        nb = (L + 7) // 8
        got = recv_one_frame(ats.dma, nb)
        exp = expected_words(seq, fl, cls, L, arr, pace=True)
        rx_seq = int((got[1] >> np.uint64(32)) & np.uint64(0xFFFF))
        rx_order.append(rx_seq)
        ok = np.array_equal(got, exp)
        print('  S2MM recv #%d: got frame seq=%d (expected seq=%d), payload=%s' % (
            len(rx_order), rx_seq, exp_seq, 'MATCH' if ok else 'MISMATCH'))
        if not ok or rx_seq != exp_seq:
            bad += 1

    ats.dma.sendchannel.wait()
    txbuf.freebuffer()
    ats.wait_events(len(frames))
    ev = ats.events()
    cnt = ats.counters()
    print('  S2MM received frame order: %s (expected %s)' % (rx_order, expected_tx_order))
    print('  counters: RX=%d TX=%d DROP=%d (expect 6/4/2), events=%d' % (
        cnt['rx'], cnt['tx'], cnt['drop'], len(ev)))
    ok_all = (bad == 0 and rx_order == expected_tx_order
              and cnt['rx'] == 6 and cnt['tx'] == 4 and cnt['drop'] == 2)
    print('  S2MM T2:', 'PASS' if ok_all else 'FAIL')
    return ok_all


def main(ol):
    ats = ATS(ol.ats_axi_0, ol.axi_dma_0)
    ok1 = test_t1_payload_sizes(ats)
    ok2 = test_t2_shaped_and_dropped(ats)
    # Restore default OUT_SINK=1 state
    ats.start_clean()
    print('\nS2MM END-TO-END DATAPATH RESULT:', 'ALL PASS' if (ok1 and ok2) else 'FAIL')
    return ok1 and ok2


if __name__ == '__main__':
    main(Overlay('/root/jupyter_notebooks/ats/ats.bit'))
