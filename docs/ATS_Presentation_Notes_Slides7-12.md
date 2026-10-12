# ATS Mid-Sem Presentation: Key Points to Remember (Slides 7-12)

Covers: RTL architecture, simulation setup, testbench design, test values and why they were chosen, graphs, results, future work, conclusion.
Sources checked: `ats_top.v`, `ats_timer.v`, `ats_ingress.v`, `ats_scheduler.v`, `ats_sync_fifo.v`, `ats_tx_select.v`, `tb_ats_top.v`, `ats_results.csv`.

Items marked **[inferred]** are my reasoning about *why* a value was chosen (the code does not state it). Be ready to say "chosen for ..." rather than claim it was a standard requirement.

---

## 0. Things on the slides to double-check before presenting

| Slide | Issue | Suggested handling |
|---|---|---|
| 7 | "Latches incoming **48-bit** descriptor {ID, Flow, Class, Length}" | Actual fields are 16+4+2+16 = **38 bits**. 48 is a byte-aligned/padded figure. Say "about 38 bits of fields (padded to 48)", or fix the slide. |
| 7 | `ats_timer`: "synchronized local timestamping" | The timer is **local**, not network-synchronised. "Synchronized" can contradict the whole ATS argument. Say "common local time shared by all blocks". |
| 7 | FIFO width 164 bits | Correct for the RTL (16+4+16+64+64). The report (`main.tex`) still says 116 bits; slide and report disagree. |
| 8 | "Vivado 2022.1 xsim" | The earlier notes (README) mention xsim 2025.2 for the run. Know which version you actually ran. |
| 9 | Test 1: "spaces 1000 B frames by 80 us" | Only frames 2->3->4 are 80 us apart. Frame 1->2 is 40 us (100 -> 140). Be precise. |
| 10 | Test 4: Frame 17 "**preempts** queued Classes 1 and 0" | There is **no preemption**. Frame 17 *wins arbitration* when the link becomes free; it still waited 6 us for frame 14 on the wire. |
| 11 | Future-work board is KRIA KR260 | Make sure the target is consistent with the report (which says Artix-7/Kintex-7 style boards). |

---

## 1. Slide 7: Modular Hardware Architecture (RTL)

### Data path
```
in_*  -> ats_ingress -> ats_scheduler -> [FIFO class 0..3] -> ats_tx_select -> tx_*
              ^               ^                                    ^
              +----------- ats_timer (now_ns) -------------------+
```
Receive -> time-stamp -> shape (eligibility time or drop) -> queue by class -> strict-priority selection -> transmit.

### Top-level parameters (`ats_top.v`)

| Parameter | Value | Meaning |
|---|---|---|
| `CLK_PERIOD_NS` | 1 | 1 ns tick (simulation) |
| `LINK_MBPS` | 1000 | Egress link 1 Gbit/s |
| `TS_W` | 64 | Timestamp width |
| `ID_W` | 16 | Frame ID |
| `FLOW_W` | 4 | 16 flows |
| `GROUP_W` | 3 | 8 scheduler groups |
| `CLASS_W` | 2 | 4 traffic classes |
| `LEN_W` | 16 | Frame length (bytes) |
| `Q_DEPTH` | 32 | Descriptors per class FIFO (power of 2) |

Derived: `NC = 4` classes; `QW = ID_W + FLOW_W + LEN_W + 2*TS_W = 164 bits` (descriptor stored in FIFO: {id, flow, len, arrival, elig}). Class is not stored because there is one FIFO per class.

### Module-by-module

| Module | Role | Key details |
|---|---|---|
| `ats_timer` | Local clock | 64-bit `now_ns`, `+CLK_PERIOD_NS` each clock, reset to 0. No sync with anything. 2^64 ns ~ 584 years, so no wrap handling. |
| `ats_ingress` | Time-stamping | `in_valid` pulses when the **last bit** arrives (store-and-forward). Registers descriptor, sets `req_arrival <= now_ns`, passes `req_valid` one clock later. |
| `ats_scheduler` | 802.1Qcr algorithm | Per-flow config (CIR, CBS, MaxRes, group) and state (`bucket_empty` = T_BE); per-group state (`group_elig` = T_GE). Computes `T_SE`, `T_BF`, `T_E`, drop decision, and updates state. Whole calculation in **one clock**. |
| `ats_sync_fifo` | Per-class queue | Depth 32, width 164, **first-word-fall-through** (head visible on `dout`). Pointers have one extra bit so `count = wr - rd` separates full (=DEPTH) from empty (=0). Write ignored when full; read ignored when empty. |
| `ats_tx_select` | Arbiter + link model | Class *ready* if FIFO not empty **and** `now_ns >= head.elig`. Highest ready class wins. Link busy for `len*8000/LINK_MBPS` ns. Non-preemptive. Pulses `tx_valid` with start/end time. |
| `ats_top` | Integration | Generate-loop builds 4 FIFOs. FIFO written only if `res_valid && !res_drop && res_class == c`. Counters: `drop_count`, `overflow_count`, `tx_count`. |

### Scheduler design decisions (be ready to justify)

| Decision | Reason |
|---|---|
| Times are **signed** | Bucket starts full: on configuration `T_BE = now - EmptyToFull`, which is negative right after reset. |
| Bucket starts **full** on config | A flow that has never sent has saved up its full burst allowance. |
| `cfg_ats_en` mask (`4'b1100`) | Only classes 3 and 2 are shaped; 1 and 0 are best-effort, `T_E = T_arr`. Shows ATS coexisting with normal traffic. |
| CIR = 0 -> not shaped | `bytes_to_ns` returns 0, so an unconfigured flow never hangs. |
| Unconfigured MaxRes = `T_INF` | Never dropped. |
| On drop: **no state update** | Dropped frame used no tokens, group time unchanged (standard requirement). |
| Division `/` used directly | Phase 1 behavioural model; result truncated to whole ns. To be replaced by precomputed constants for synthesis. |
| Debug outputs `res_bucket_empty`, `res_sched_elig`, `res_group_elig` | Let the testbench print the inputs of the `max()` for every frame. |

### Selector behaviour
- **Strict priority**: loop scans class 0 -> 3; later (higher) ready classes overwrite `win`, so the highest ready class wins.
- **FIFO order inside a class**: only the head is examined; frames behind it wait even if eligible.
- **Eligible != transmitted**: link may be busy or a higher class may win.
- **Link time**: 1000 B = 8 us, 1500 B = 12 us, 500 B = 4 us at 1 Gbit/s.

### Pipeline latency (~3 clock cycles)
Edge 1: ingress registers frame and stamps arrival. Edge 2: scheduler registers `res_elig`. Edge 3: descriptor written to FIFO, and selector starts transmission if link free. Hence a frame that is eligible on arrival starts at **arrival + ~3 ns** (e.g. 100.003 us), while a frame already waiting in the queue starts exactly at its eligibility time (e.g. frame 3 at 220.000 us).

---

## 2. Slide 8: Simulation Setup

| Item | Value / Reason |
|---|---|
| Simulator | Vivado xsim, behavioural simulation, top = `tb_ats_top` |
| Clock | `always #0.5 clk = ~clk` with `timescale 1ns/1ps` -> period 1 ns (1 GHz). **1 tick = 1 ns**, so every timestamp is an exact integer ns and expected values can be computed by hand with no rounding. |
| Reset | `rst_n = 0` for 5 cycles, then released |
| Link | 1 Gbit/s (`LINK_MBPS = 1000`) |
| ATS classes | `cfg_ats_en = 4'b1100`: classes 3, 2 shaped; 1, 0 plain strict priority |
| Stimulus timing | Driven on the **falling edge**; DUT samples on rising edge -> avoids race conditions |
| `PROC_DELAY_NS = 3` | Models ingress -> scheduler -> queue -> tx pipeline (3 ticks) |
| Output | Tcl console log per frame, final PASS/FAIL table, `ats_results.csv` (source of report graphs) |
| Run | "Run Behavioral Simulation", then `run all` once (testbench ends with `$finish`) |

**Figure 2 (flow configuration log)** shows the `config_flow` printouts: CIR, CBS, MaxResidenceTime, group for each configured flow.

### Flow configuration (all buckets start full)

| Flow | Class used | CIR (Mbit/s) | CBS (B) | MaxResidenceTime | Group | Used in |
|---|---|---|---|---|---|---|
| 0 | 3 | 100 | 1500 | 1 ms | 0 | Tests 1, 5 |
| 4 | 2 | 100 | 1500 | 1 ms | 2 | Test 2 |
| 5 | 2 | 100 | 1500 | 1 ms | 2 | Test 2 (same group as flow 4) |
| 7 | 3 | 100 | 1500 | **50 us** | 4 | Test 3 |
| 8 | 3 | **200** | 1500 | 1 ms | 5 | Test 4 |
| 1, 9, 10 | 0 / 1 | not configured | | | | Tests 1, 4 (unshaped) |

---

## 3. Testbench Mechanics

| Piece | What it does |
|---|---|
| `config_flow(flow, cir, cbs, maxres_ns, group)` | Writes one flow's config via `cfg_we` pulse; scheduler sets bucket full |
| `frame_at(t, id, flow, class, len)` | Waits until `now_ns == t`, pulses `in_valid` for one cycle. **t is the frame's ArrivalTime**, so every scenario is deterministic |
| `expect_tx(id, elig, start)` / `expect_drop(id)` | Stores hand-calculated expected eligibility time and ideal start time (or expected drop) |
| Monitors (always @posedge clk) | Peek at `dut.u_scheduler` and `tx_valid`; log tokens, the three `max()` terms, held time, link start/end |
| `report` task | Prints table, counts PASS/FAIL, writes `ats_results.csv` |

### Pass criteria (self-checking)
- **Transmitted frame**: scheduler decided, not dropped, actually sent, `eligibility == expected` (exact), and `expected_start <= start <= expected_start + 3 ns`.
- **Dropped frame**: scheduler decided, flagged dropped, **never transmitted**.
- Result: **22/22 PASS**, 20 transmitted, 2 dropped, 0 overflow.

### Log field to explain
`tokens = (arrival - BucketEmptyTime) * CIR / 8000`, capped at CBS. A **negative** token count means tokens already promised to earlier frames still waiting (tokens are reserved at arrival by moving T_BE forward).

---

## 4. Why These Test Values Were Chosen

| Value | Reason |
|---|---|
| 1 GHz / 1 ns tick | Exact integer timestamps; no rounding in hand calculations |
| 1 Gbit/s link | 1 byte = 8 ns; 1000 B = 8 us, 1500 B = 12 us, 500 B = 4 us (round numbers) |
| CIR 100 Mbit/s | = 12.5 B/us = **80 ns per byte** -> 1000 B needs exactly 80 us of tokens; divides 8000 evenly so division has no truncation **[inferred]** |
| CIR 200 Mbit/s (flow 8) | = 40 ns per byte; different CIR to show per-flow parameters; also divides 8000 evenly **[inferred]**. Its rate is not stressed since Test 4 sends one frame on a full bucket |
| CBS 1500 B | Equals a maximum standard Ethernet payload/frame size, so a full bucket holds exactly one max frame **[inferred]**. With 1000 B frames it gives 1.5 frames of burst credit (which is why frame 2 must wait) |
| 1000 B frames, 8 us apart | 8 us is the 1000 B wire time at 1 Gbit/s, so the sender transmits **back-to-back at line rate**: worst-case burst into a 100 Mbit/s shaper |
| MaxResidenceTime 1 ms (default) | Large enough that normal tests never drop |
| MaxResidenceTime **50 us** (flow 7) | Small enough that frames needing ~100 us wait (104, 96 us) are dropped while 0, 32, 20 us pass |
| Test spacing (~100 -> 400 -> 600 -> 800 -> 1000 us) | Queues and links drain between tests; separate flows/groups per test so tests do not influence each other (Tests 1 and 5 reuse flow 0 on purpose, with 700 us idle so the bucket refills) |
| Test 5: 500 B frames, 4 us apart | 4 us = 500 B wire time at 1 Gbit/s (line rate). 3 x 500 B = 1500 B = CBS, so exactly three frames pass before shaping |
| Test 4: 1500 B frames on classes 0/1/3 | 1500 B = 12 us on the wire, giving a visible busy window (800 -> 812 us) in which other frames queue |

---

## 5. Slides 9-10: Test-by-Test Results and Graphs

Flow 0 reference numbers: CIR 100 Mbit/s = 12.5 B/us; 1 byte = 80 ns; 1000 B -> 80 us; 500 B -> 40 us; empty-to-full of 1500 B -> 120 us.

### Test 1 -- Shaping (Frames 1-5), Figure 4 (token level of flow 0)

| Frame | Arrival (us) | Eligible (us) | Held (us) | TX start (us) | Why |
|---|---|---|---|---|---|
| 1 | 100 | 100 | 0 | 100.003 | Bucket full (1500 B), sends, 500 B left |
| 2 | 108 | 140 | 32 | 140.003 | Has 500+100 B, needs 1000 B -> 400 B more = 32 us |
| 3 | 116 | 220 | 104 | 220.000 | Bucket empty at 140; +1000 B = +80 us |
| 4 | 124 | 300 | 176 | 300.000 | +80 us |
| 5 (class 0) | 132 | 132 | 0 | 132.003 | Unshaped, overtakes frames 3 and 4 |

- Proves: CBS burst allowance, CIR spacing (80 us per 1000 B), shaping one flow does not block other classes.
- Frame 2 starts at 140.003 because frame 5 occupied the link until 140.003.
- **Graph reading**: x = time, y = tokens. Rising ramps have slope 12.5 B/us (CIR). Vertical drops = a frame taking 1000 B. Dots on the 1000 B line = frames 2, 3, 4 becoming eligible exactly when 1000 tokens exist. After 300 us the bucket refills and **saturates at 1500 B at 420 us** (300 + 120 us) -> CBS cap.
- Note: the graph draws consumption at eligibility time; hardware reserves tokens at arrival (negative values in log). Both give identical eligibility times.

### Test 2 -- Scheduler group (Frames 6-8), Figure 5

| Frame | Flow | Arrival | Eligible | TX start |
|---|---|---|---|---|
| 6 | 4 | 400 | 400 | 400.003 |
| 7 | 4 | 408 | 440 | 440.000 |
| 8 | 5 | 416 | **440** | 448.000 |

- Frame 8's **own bucket is full** (could go at 416) but group 2's `T_GE = 440`, so it waits (held 24 us).
- It starts at 448 because frame 7 occupies the link 440 -> 448.
- Proves: interleaved-regulator FIFO ordering, and eligible != transmitted.
- Graph: blue = on wire, dashed red = held, triangles = arrival, dots = eligible.

### Test 3 -- MaxResidenceTime (Frames 9-13), Figure 6

| Frame | Arrival | Would be eligible | Held | Result |
|---|---|---|---|---|
| 9 | 600 | 600 | 0 | sent |
| 10 | 608 | 640 | 32 us | sent |
| 11 | 616 | 720 | 104 us | **dropped** (> 50) |
| 12 | 624 | 720 | 96 us | **dropped** (> 50) |
| 13 | 700 | 720 | 20 us | sent |

- Frame 13 gets 720 us, the same as if 11 and 12 never existed -> **dropped frames consumed no tokens and did not change T_BE / T_GE**.
- Graph: bars = residence time; dashed line = 50 us limit; teal = accepted, red = dropped.

### Test 4 -- Strict priority on a busy link (Frames 14-17), Figure 7

| Frame | Class | Len | Arrival | TX start |
|---|---|---|---|---|
| 14 | 0 | 1500 B | 800 | 800.003 (link free) |
| 15 | 0 | 1500 B | 802 | 832.003 (last) |
| 16 | 1 | 1000 B | 804 | 824.003 |
| 17 | 3 (ATS, flow 8) | 1500 B | 806 | **812.003** (first after 14) |

- All four are eligible immediately (frame 17: flow 8 bucket full). At 812 us the link frees and the **highest ready class wins**: 17 -> 16 -> 15.
- Frame 17 still waits ~6 us (806 -> 812) for frame 14: **no preemption** (frame on wire is never interrupted).
- Proves: strict-priority selection, non-preemptive link, eligibility vs transmission time.

### Test 5 -- Burst after idle (Frames 18-22), Figure 8

| Frame | Arrival | Tokens (B) | Eligible | Held |
|---|---|---|---|---|
| 18 | 1000 | 1500 | 1000 | 0 |
| 19 | 1004 | 1050 | 1004 | 0 |
| 20 | 1008 | 600 | 1008 | 0 |
| 21 | 1012 | 150 | **1040** | 28 us |
| 22 | 1016 | -300 | **1080** | 64 us |

- Flow 0 idle since 300 us, so the bucket is full again (refilled by 420 us). 3 x 500 B = CBS pass at line rate (+50 B earned per 4 us gap), then frames are spaced at CIR (500 B per 40 us).
- **Graph reading**: orange = offered bytes (arrivals), blue = released bytes, dashed = bound `1500 + 12.5*(t-1000)`. Offered crosses above the bound; **released never exceeds it and touches it at 1040 and 1080 us** -> shaper is exactly as permissive as allowed, never more. This is the arrival-curve guarantee downstream switches rely on.

### Figure 3 / summary table
`ats_results.csv` columns: arrival, eligibility, held, tx start/end, latency (= tx_end - arrival), dropped, expected values, PASS/FAIL. All 22 rows PASS. Latency of a normal unshaped/eligible frame is ~8.003 us for 1000 B (8 us wire time + 3 ns pipeline).

---

## 6. Slide 11: Future Work

| Item | Why it is needed |
|---|---|
| Synthesisable RTL | Replace `/` with precomputed ns-per-byte (or reciprocal) constants and multipliers |
| Scheduler pipelining | Whole algorithm is currently one combinational path per clock; split into stages for timing closure |
| Real clock (e.g. 125 MHz) | 1 GHz/1 ns tick is simulation-only; 125 MHz is the Gigabit Ethernet clock; set `CLK_PERIOD_NS` accordingly (8 ns) |
| AXI4-Stream + BRAM payload FIFOs | Currently only descriptors move; real design needs payload buffering |
| Narrower timestamps / BRAM state | 64-bit times and register arrays do not scale; use modular compare and block RAM with read-modify-write pipeline |
| Deploy on KRIA KR260 | Measure LUTs, FFs, BRAMs, DSPs, Fmax and real latency |

Known Phase 1 limitation: an unconfigured flow (CIR = 0) placed in an ATS class would be "not shaped" yet still update group 0's `T_GE`. Never happens in the tests (unconfigured flows use classes 0/1).

---

## 7. Slide 12: Conclusion Points

- Complete one-egress-port ATS (16 flows, 8 groups, 4 classes) modelled in Verilog and verified in simulation; 22/22 checks match hand calculations.
- Shows bounded behaviour **without any global clock synchronisation** (only the local `ats_timer`).
- Corner cases covered: rate shaping, burst after idle, group ordering, residence-time drop with no state change, strict priority with non-preemption.
- Gives a verified golden reference for the FPGA implementation in the next phase.

References: [1] IEEE 802.1Q-2022 (includes 802.1Qcr); [2] Zhou et al. 2019 (ATS analysis); [3] Zhou et al. 2020 (FPGA mapping of TSN scheduling/shaping); [4] Ben Ahmed et al. 2024 (AIST-TSN FPGA switch); [5] Qi et al. 2020 (OpenTSN).

---

## 8. Likely Questions: One-Line Answers

| Question | Answer |
|---|---|
| Why 1 GHz clock? | 1 tick = 1 ns, exact integer timestamps for hand verification; real FPGA would use ~125 MHz. |
| Why descriptors, not payload? | Shaping depends only on flow, class, length and time. |
| Why 164 bits per FIFO entry? | 16 id + 4 flow + 16 len + 64 arrival + 64 eligibility (class implied by which FIFO). |
| Why 64-bit time? | ~584 years at 1 ns, no wrap-around logic. |
| Why signed times? | Bucket starts full, so initial T_BE is negative. |
| Why is there a +3 ns in start times? | Pipeline: ingress, scheduler, FIFO write, then selector (3 clocks). Frames already queued start exactly on time. |
| How does the testbench know a result is right? | Expected eligibility/start calculated by hand per frame; exact match on eligibility, start within 3 ns window, drops must never transmit. |
| Why do drops not affect Frame 13? | Dropped frames skip the state update, so T_BE and T_GE stay unchanged. |
| Difference between eligible and transmitted? | Eligible = shaper allows it; transmitted = actually on wire, may be later (busy link, priority). |
| Why is frame 8 delayed though its bucket is full? | Group 2 eligibility time (440 us) set by frame 7; FIFO order must be kept. |
| Why can frame 17 not start at 806 us? | Link busy with frame 14 until 812 us; no preemption. |
| Why did frame 5 overtake frames 3 and 4? | Class 0 is unshaped (T_E = arrival) and frames 3/4 are held in the class-3 queue until 220/300 us. |
| What does Figure 5/8 prove? | Released bytes never exceed `b + r*t`, i.e. burst bound is enforced. |
| Does this run on hardware yet? | No; behavioural simulation. Synthesis, pipelining and board deployment are the next phase. |
| Is there frame preemption (802.1Qbu)? | No; non-preemptive link model, out of scope. |
| What are the counters for? | `drop_count` (MaxRes drops), `overflow_count` (class FIFO full), `tx_count` (frames sent). |
