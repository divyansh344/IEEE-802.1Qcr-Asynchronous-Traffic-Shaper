# ATS Mid-Sem Presentation: Key Points to Remember (Slides 1-6)

Project: IEEE 802.1Qcr Asynchronous Traffic Shaper (ATS) on FPGA for Time-Sensitive Networking (TSN)

---

## 1. Background: Ethernet -> TSN -> ATS

| Stage | Key point |
|---|---|
| Standard Ethernet | Best-effort. Frames wait in FIFO queues with no bound on waiting time (latency and jitter unbounded). |
| Why it fails | Cars (brake/ADAS ~100 us), factory robots (cyclic control), avionics need bounded latency. A late frame is as bad as a lost one. |
| TSN (IEEE 802.1) | Family of standards adding bounded latency, low jitter, zero congestion loss to Ethernet. |
| Burst problem | A flow within its average rate can still send a burst. Bursts fill downstream queues, and **grow hop by hop** as frames bunch up. |
| Fix | (1) Limit burstiness per flow (shaping). (2) Re-shape at **every hop**. |

### TSN shapers compared

| Shaper | Standard | Idea | Drawback |
|---|---|---|---|
| Credit-Based Shaper | 802.1Qav | Credits per traffic class | Per class, not per flow; weak multi-hop bounds |
| Time-Aware Shaper (TAS) | 802.1Qbv | Gates open/close on global schedule (GCL) | Needs network-wide clock sync (802.1AS/PTP) + offline NP-hard scheduling; fails if sync fails; mainly cyclic traffic |
| **ATS** | **802.1Qcr** | Per-flow token bucket via timestamps | Needs per-flow state |

**"Asynchronous"** = each switch uses only its own local clock. No global time, no global schedule. Bounded latency still holds because every hop enforces burst limit `b + r*t` (network calculus).

---

## 2. Essential Terminology

| Term | Meaning |
|---|---|
| Frame | One Ethernet packet; only its length L (bytes) matters for shaping |
| Flow / stream | All frames from one application; each has its own token bucket (4-bit ID -> 16 flows) |
| Traffic class | Output priority queue (2-bit -> 4 classes; 3 = highest). Classes 3, 2 shaped; 1, 0 best-effort |
| Ingress / Egress | Port where frame enters / leaves; project models one egress port |
| Store-and-forward | Whole frame received first; **ArrivalTime = moment last bit received** |
| Line rate | Egress link speed (1 Gbit/s -> 1 byte = 8 ns; 1000 B = 8 us) |
| Descriptor | Small record {ID, flow, class, length, times} representing a frame; payload not moved |
| CIR (r) | Committed Information Rate: token refill rate / average allowed rate |
| CBS (b) | Committed Burst Size: bucket capacity / max burst |
| Token bucket | Holds up to CBS tokens (1 token = 1 byte), refills at CIR; frame of L bytes needs L tokens |
| Eligibility time | Earliest time a frame is *allowed* to leave |
| Transmission time | When it actually starts on the wire (>= eligibility; link may be busy) |
| Scheduler group | Several flows sharing one FIFO (interleaved regulator) |
| MaxResidenceTime | Max time a frame may be held in the shaper; beyond it, frame is dropped |
| Strict priority | Highest-priority ready class always transmits first |
| Non-preemptive | A frame on the wire is never interrupted |

**Eligible != transmitted.** ATS decides *when* a frame may go; the transmission selector decides *which* eligible frame goes next on a free link.

---

## 3. Token Bucket Fundamentals

- Tokens arrive at rate CIR; capacity is CBS; excess tokens overflow and are lost.
- Long-term rate <= CIR; largest burst <= CBS.
- Arrival-curve bound over any window of length d:

```
bytes(d) <= b + r * d        (b = CBS, r = CIR)
```

- This line is the burst bound used in network calculus to compute worst-case latency.

---

## 4. Core Idea of 802.1Qcr: No Token Counter

- Naive design: add tokens every clock for every flow (many adders, fractional-rate problems).
- ATS: store **one timestamp per flow**, compute only when a frame arrives.
- **BucketEmptyTime (T_BE)** = time at which the bucket was/will be empty.

```
Tokens(t) = min( CBS, (t - T_BE) * CIR )
```

---

## 5. Formulas (Slide 6)

All durations in ns; L in bytes; CIR in Mbit/s.

```
D_LR = 8000 * L   / CIR      LengthRecoveryDuration (time to earn L tokens)
D_EF = 8000 * CBS / CIR      EmptyToFullDuration     (time to fill empty bucket)
T_SE = T_BE + D_LR           SchedulerEligibilityTime (bucket has L tokens)
T_BF = T_BE + D_EF           BucketFullTime
T_E  = max(T_arr, T_GE, T_SE)   EligibilityTime
```

**Why 8000?** 1 byte = 8 bits; at R Mbit/s one bit lasts 1000/R ns, so one byte lasts 8000/R ns.

**Three terms in max():**
1. `T_arr`: cannot leave before arrival.
2. `T_GE`: cannot overtake earlier frame of same group (FIFO order).
3. `T_SE`: cannot leave before enough tokens exist.

### Accept / drop rule

```
if (T_E - T_arr) <= MaxResidenceTime:     accept
    T_GE = T_E
    if T_E < T_BF:  T_BE = T_SE
    else:           T_BE = T_SE + (T_E - T_BF)     // bucket was full, excess tokens lost
else:
    discard frame                                   // no state change
```

- Dropped frame: **T_BE and T_GE unchanged**, consumes no tokens (shown by Test 3: frame 13 gets the same time as if 11, 12 never existed).
- Tokens are effectively **reserved at arrival** by moving T_BE forward; hence negative token counts appear in logs (tokens promised to earlier waiting frames).

### Derivation of T_BE update
- After frame leaves at E: remaining tokens = tokens(E) - L; new T_BE = E - (tokens(E) - L)/CIR.
- Not capped (E < T_BF): new T_BE = T_BE + L/CIR = T_SE.
- Capped at CBS (E >= T_BF): new T_BE = T_SE + (E - T_BF).

---

## 6. Scheduler Groups (Interleaved Regulator)

- One FIFO per flow is too costly; flows of a group share one FIFO.
- In a FIFO a frame cannot leave before the one ahead, so `T_GE[g]` = last eligibility time in group g.
- Example (Test 2): frame 8's own bucket allows 416 us, but group eligibility is 440 us, so it waits.

---

## 7. Slide-wise Key Points

### Slide 1: Title
- NIT Rourkela, EE Dept, Research Project I (EE 4095); Manjeet Marandi (123EE0296), Divyansh Tripathi (123EE0344); guide Prof. Suman Kumar Dey.

### Slide 2: Introduction
- Best-effort Ethernet, unbounded queuing delay/jitter.
- Critical traffic (automotive, industrial, avionics) needs deadlines.
- TSN gives bounded latency, low jitter, zero congestion loss.
- Core challenge: burst accumulation over multiple hops.
- ATS: per-flow token-bucket regulation, local clocks only, no sync vulnerability (unlike TAS).
- FPGA: nanosecond line-rate timestamp math and queue arbitration; software/OS jitter unacceptable.

### Slide 3: Literature Review
- UBS (Specht and Samii) -> standardized as IEEE 802.1Qcr-2020 (in 802.1Q-2022).
- Zhou et al. 2019 (ASTESJ): ATS analysis; Token Bucket Emulation via T_BE; LRQ (Length-Rate Quotient) as the alternative algorithm; both obey `l(d) <= b + d*r`.
- Zhou et al. 2020 (IEEE Access): split into **scheduler** (eligibility) and **selector** (strict-priority arbitration).
- Ben Ahmed et al. 2024 (AIST-TSN): ATS switch on AMD Xilinx FPGAs (KC705, Alveo).
- OpenTSN (Qi et al. 2020): open-source TSN with descriptor-style pipelines.
- These guided the modular, descriptor-based design.

### Slide 4: Motivation
- TAS: needs sub-microsecond global sync (PTP); sync faults disable shaping; offline GCL scheduling is NP-hard and rigid to change.
- ATS: local oscillators, adapts to dynamic/sporadic traffic, bounded latency without coordination.
- FPGA: deadlines in microseconds, packets every few hundred ns at 1G/10G, parallel pipelining, descriptor abstraction, reconfigurable CIR/CBS/classes.

### Slide 5: Objective
- Model the 802.1Qcr token-bucket eligibility algorithm.
- Modular Verilog egress port: timer, ingress, scheduler, per-class FIFOs, TX selector.
- 16 flows, 8 scheduler groups, 4 classes, strict-priority, non-preemptive.
- Self-checking Vivado testbench (5 tests, 22 frames) vs hand-calculated values.
- Verified behavioural reference for FPGA synthesis in next phase.

### Slide 6: Algorithmic Model
- Parameters CIR (r), CBS (b); state T_BE only.
- Tokens(t) = min(b, (t - T_BE)*r); D_LR, D_EF with factor 8000.
- T_SE = T_BE + D_LR; T_GE preserves group FIFO order; T_E = max(T_arr, T_GE, T_SE).
- Discard if (T_E - T_arr) > MaxResidenceTime; no token deduction.

---

## 8. Design Nuances Worth Knowing

| Item | Detail |
|---|---|
| Modules | `ats_timer`, `ats_ingress`, `ats_scheduler`, `ats_sync_fifo`, `ats_tx_select`, `ats_top` |
| Timer | 64-bit local counter `now_ns`, +1 ns/clock; never wraps (2^64 ns ~ 584 years) |
| Simulation clock | 1 GHz so 1 cycle = 1 ns -> exact integer hand calculations. Real FPGA would use ~125 MHz |
| Descriptor | Shaping depends only on flow, class, length, time; payload irrelevant |
| Descriptor width in FIFO | 164 bits in current RTL (16 ID + 4 flow + 16 len + 64 arrival + 64 elig); report text says 116 bits (assumes 40-bit timestamps). Be consistent when answering |
| FIFO | Depth 32 per class, first-word-fall-through, extra pointer bit to tell full vs empty |
| Signed times | Bucket starts **full**: T_BE = now - D_EF (negative just after reset) |
| Unshaped classes | `cfg_ats_en` mask; classes 1, 0 get T_E = T_arr |
| CIR = 0 | Treated as not shaped; unconfigured MaxRes = infinite (never dropped) |
| Latency in pipeline | ~3 clock cycles (3 ns) between arrival and transmit start when immediately eligible |
| Link model | Busy for `len*8000/LINK_MBPS` ns; non-preemptive |
| Phase 1 simplifications | Division in one clock cycle, 64-bit times, registers instead of BRAM, descriptors only, 1 egress port |

---

## 9. Results Snapshot (for reference if asked)

- 22/22 checks PASS; 20 frames transmitted, 2 dropped, 0 FIFO overflows.
- Flow 0: 100 Mbit/s, CBS 1500 B -> 1000 B frame needs 80 us of tokens; 500 B needs 40 us; empty-to-full 120 us.
- Test 1 (shaping): frames eligible at 100, 140, 220, 300 us; class-0 frame unaffected.
- Test 2 (group): frame 8 held to 440 us, sent at 448 us.
- Test 3 (MaxRes 50 us): frames 11, 12 dropped (104, 96 us); frame 13 held only 20 us.
- Test 4 (strict priority): order 17 -> 16 -> 15 after frame 14; no preemption.
- Test 5 (burst after idle): three 500 B frames at line rate, then spaced 40 us by CIR.

---

## 10. Likely Questions: One-Line Answers

| Question | Answer |
|---|---|
| Why "asynchronous"? | No network-wide clock sync; each switch uses its own oscillator. |
| How is latency bounded without sync? | Every hop enforces `b + r*t`, so bursts never grow; network calculus gives a finite bound. |
| Why not just strict priority? | It doesn't protect flows from one another; a bursty high-priority flow starves others. ATS shapes per flow. |
| ATS vs TAS? | TAS needs global sync + offline schedule; ATS needs neither. They can also be combined (ATS before TAS). |
| Why timestamps instead of token counters? | One stored value per flow, computed only on arrival; no per-cycle adders. |
| Why 8000? | 8 bits/byte x 1000/CIR ns per bit. |
| Why scheduler groups? | Shared FIFOs save memory; T_GE keeps FIFO order. |
| Why drop on MaxResidenceTime? | Protect buffers and latency guarantees from misbehaving flows; no state change on drop. |
| Eligibility vs transmission time? | Eligible = permitted by shaper; transmission = actually on wire, may be later (busy link, higher priority). |
| Why descriptors? | Shaping depends only on metadata, not payload. |
| Why 1 GHz in simulation? | 1 cycle = 1 ns -> exact hand-verifiable timing. |
| Division in RTL? | Phase 1 behavioural only; later replace with precomputed reciprocal constants + multiplier. |
| Best-effort traffic handling? | Unshaped classes bypass buckets (T_E = T_arr), arbitrated by strict priority. |
| What if bucket is full on arrival? | T_SE <= T_arr, so frame is eligible immediately (subject to group and link). |
| Jitter? | Variation in packet delay between successive packets of a stream. |
