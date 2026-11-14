# Asynchronous Traffic Shaper (IEEE 802.1Qcr): Simulation (Phase 1) and FPGA (Phase 2)

Standard ("normal") Asynchronous Traffic Shaper for Time-Sensitive Networking (TSN),
written in **plain Verilog-2001** for **AMD/Xilinx Vivado 2022.1**, target board **AMD Kria KR260**.

This README is the hand-off document for anyone (human or AI agent) continuing the work.
It records what exists, how it works, what has been verified, and what comes next.
The detailed step-by-step Phase 2 guide is in **[README_PHASE2_PLAN.md](README_PHASE2_PLAN.md)**.

---

## 1. Status at a glance

| Phase | Goal | Status |
|---|---|---|
| **Phase 1: simulation** | Understand and report the 802.1Qcr ATS algorithm with a behavioural Verilog model | **Done** (mid-semester report). All 22 self-checks pass in Vivado 2022.1 xsim and Icarus Verilog |
| **Phase 2: FPGA** | Synthesizable ATS running in real time on the **Kria KR260** | **Done (M0–M7 verified on KR260 hardware, 2026-11-12).** RTL, AXI-Lite wrapper (`ats_axi`), IP packaging, block design + bitstream (WNS +3.855 ns @ 100 MHz), and board experiments E1–E8 all pass with 0 golden-model mismatches |

| Item | Location |
|---|---|
| Phase 1 Vivado project | `ATS_RP.xpr` (part still `xc7z020`/ZedBoard; fine for simulation, **do not synthesize Phase 1 code**) |
| Phase 1 sources | `ATS_RP.srcs/sources_1/imports/files/`, testbench `ATS_RP.srcs/sim_1/imports/Downloads/` |
| Phase 2 synthesizable core | `phase2_fpga_rtl_backup/` (reviewed and verified; not part of `ATS_RP.xpr`) |
| Phase 2 AXI-Lite wrapper & guide | `phase2_step_B/` (`ats_axi.v`, `tb_ats_axi.v`, `GUIDE_STEP_B_TO_F.md`) |
| Phase 2 plan & measured results | `README_PHASE2_PLAN.md` and **[`PHASE2_RESULTS_AND_STATS.md`](PHASE2_RESULTS_AND_STATS.md)** (complete post-implementation resource/timing/power tables + E1–E8 & S2MM tables for report writing) |
| Phase 2 Vivado projects | `D:/Vivado_projects/ATS_KR260/` (IP project) and `D:/Vivado_projects/ATS_KR260_BD/` (system block design) |
| Phase 2 PYNQ software & results | `sw/` (driver, golden model, E1–E8 + S2MM scripts, `sw/results/`, and plots in `sw/results/figures/`) |

---

## 2. Project goal and scope decisions

- Goal: build a **standard 802.1Qcr ATS**, not a research-novelty variant.
- A research-topic route (cut-through/low-latency ATS, many-flow scaling, LRQ vs TBE vs
  Paternoster hardware comparison) was explored from three papers and then **explicitly
  dropped**. Do not steer back to it unless the user asks.
- Language: **Verilog-2001**, Vivado 2022.1 (xsim for simulation).
- **Phase 1** is for learning and reporting. The model favours clarity over hardware cost:
  frames are descriptors (no payload), the scheduler works in one clock with real units
  (Mbit/s, bytes, ns), the clock is 1 GHz (1 tick = 1 ns), and the egress link is modelled at 1 Gbit/s.
- **Phase 2** is the synthesizable design for the KR260: AXI-Stream data path (64-bit beats),
  Q16.16 fixed-point rates, a 6-clock scheduler FSM, 100 MHz fabric clock (10 ns tick),
  BRAM queues, a 1 Gbit/s egress link model, and hardware timestamps for every frame.
- Board decisions (details in the plan): **Kria-PYNQ** on Ubuntu 22.04, used through VS Code
  Remote-SSH and Jupyter. Traffic is **PS DDR → AXI DMA → ATS → sink/DMA**, controlled through AXI-Lite.
  **One Ethernet cable in J10C** (Ethernet 1, PS) is enough.

---

## 3. Background: what ATS does (short version)

- ATS uses a **token bucket** per flow (not a leaky bucket): configured by
  **CIR** (Committed Information Rate) and **CBS** (Committed Burst Size).
  Bursts up to CBS pass immediately; beyond that, the flow is held to CIR.
- The standard implements it as **Token Bucket Emulation** in the *time domain*:
  each flow stores one timestamp, `BucketEmptyTime`, instead of a token counter.
- For every frame the scheduler computes an **EligibilityTime**; the frame may not be
  transmitted before it. If the frame would wait longer than **MaxResidenceTime**, it is dropped.
- Flows sharing a **scheduler group** share `GroupEligibilityTime`, so frames in a
  group never overtake each other (the "interleaved regulator").
- "Asynchronous" = no network-wide time synchronization; only a **local clock** is needed.
- Transmission selection: among traffic classes, **strict priority** (higher class index wins);
  within an ATS class, the head frame waits for its eligibility time (non-work-conserving).

Algorithm (IEEE 802.1Q-2022 ProcessFrame), implemented in `ats_scheduler.v` (both phases):

```
LengthRecoveryDuration   = length / CIR
EmptyToFullDuration      = CBS / CIR
SchedulerEligibilityTime = BucketEmptyTime + LengthRecoveryDuration
BucketFullTime           = BucketEmptyTime + EmptyToFullDuration
EligibilityTime          = max(ArrivalTime, GroupEligibilityTime, SchedulerEligibilityTime)
if (EligibilityTime <= ArrivalTime + MaxResidenceTime):
    GroupEligibilityTime = EligibilityTime
    if (EligibilityTime < BucketFullTime):
        BucketEmptyTime = SchedulerEligibilityTime
    else:
        BucketEmptyTime = SchedulerEligibilityTime + EligibilityTime - BucketFullTime
    assign EligibilityTime to frame
else:
    discard frame
```

---

# PART A: Phase 1 (simulation model, finished)

## 4. Files (Phase 1)

| File | Type | Purpose |
|---|---|---|
| `ats_top.v` | Design (top) | Wires everything; one queue per class via `generate`; drop/overflow/tx counters |
| `ats_timer.v` | Design | Local time `now_ns` (1 ns per tick in simulation) |
| `ats_ingress.v` | Design | Takes a received frame descriptor and stamps its **ArrivalTime** |
| `ats_scheduler.v` | Design | 802.1Qcr eligibility-time computation (token bucket emulation), one clock per frame |
| `ats_sync_fifo.v` | Design | FIFO queue of frame descriptors per traffic class |
| `ats_tx_select.v` | Design | Eligibility gate + strict-priority selection + 1 Gbit/s egress link model |
| `tb_ats_top.v` | **Simulation only** | Self-checking testbench, 5 tests, console explanation, CSV export |

Paths: design sources in `ATS_RP.srcs/sources_1/imports/files/`, testbench in
`ATS_RP.srcs/sim_1/imports/Downloads/`. Simulation top = `tb_ats_top`.
(The Phase 2 files have the same names but are different files; they are in `phase2_fpga_rtl_backup/`.)

---

## 5. Architecture (Phase 1)

```
  in_* (frame descriptor: id, flow, class, len)
    |
    v
 ats_ingress  -- stamps ArrivalTime = now_ns
    |
    v
 ats_scheduler -- EligibilityTime = max(arrival, GroupEligibilityTime, SchedulerEligibilityTime)
    |              drop if EligibilityTime - arrival > MaxResidenceTime
    v
 queue[class 0..3]  (FIFO of {id, flow, len, arrival, eligibility})
    |
    v
 ats_tx_select -- head frame ready when now >= eligibility; highest ready class wins;
    |             link busy for len*8 / 1 Gbit/s; no pre-emption
    v
  tx_* (one pulse per frame: start and end time on the link)

 ats_timer (now_ns) is shared by ingress, scheduler and tx_select.
```

### Parameters (`ats_top.v`)

| Parameter | Default | Meaning |
|---|---|---|
| `CLK_PERIOD_NS` | 1 | ns per clock (testbench clock is 1 GHz) |
| `LINK_MBPS` | 1000 | egress link rate |
| `TS_W` | 64 | time width (ns) |
| `ID_W` | 16 | frame id width |
| `FLOW_W` | 4 | 16 flows |
| `GROUP_W` | 3 | 8 scheduler groups |
| `CLASS_W` | 2 | 4 traffic classes |
| `LEN_W` | 16 | frame length in bytes |
| `Q_DEPTH` | 32 | frames per class queue |

### Ports

- `in_valid` + `in_id/in_flow/in_class/in_len`: one-clock pulse when a frame has been completely
  received (store-and-forward), i.e. at its ArrivalTime.
- `tx_valid` + `tx_*`: one-clock pulse when a frame starts on the egress link, with its arrival,
  eligibility, start and end times.
- `cfg_*`: configuration (section 6). `now_ns`: current time. `link_busy`: link occupied.
- `drop_count` (MaxResidenceTime), `overflow_count` (queue full), `tx_count`.
- Reset `rst_n` is **active-low, synchronous**.

---

## 6. Module details (Phase 1)

### `ats_scheduler.v`
- Configuration per flow in natural units: `cfg_cir_mbps`, `cfg_cbs_bytes`, `cfg_max_res_ns`, `cfg_group`.
  Durations are computed directly: 1 byte at R Mbit/s = 8000/R ns (integer division, truncated to ns).
- Times are **signed**, so a bucket can start **full**: on `cfg_we`,
  `BucketEmptyTime = now - CBS/CIR`.
- Classes with `cfg_ats_en[class] = 0` are not shaped (EligibilityTime = ArrivalTime).
- A flow with CIR = 0 (unconfigured) is not shaped and never dropped.
- A dropped frame does **not** change the flow or group state.
- Extra outputs `res_bucket_empty`, `res_sched_elig`, `res_group_elig` expose the inputs of the
  `max()` so the testbench log can explain every decision.

### `ats_tx_select.v`
- Head frame of class c is ready when `now_ns >= eligibility`. Frames behind it wait (FIFO).
- When the link is free, the highest ready class wins (strict priority).
- Link busy for `len * 8000 / LINK_MBPS` ns. No pre-emption.

### `ats_ingress.v`, `ats_sync_fifo.v`, `ats_timer.v`
Register stage with arrival stamp; first-word-fall-through descriptor FIFO with `count`; local ns clock.

### Configuration (one flow per `cfg_we` pulse)

| Port | Value |
|---|---|
| `cfg_flow` | flow id |
| `cfg_cir_mbps` | CIR in Mbit/s |
| `cfg_cbs_bytes` | CBS in bytes |
| `cfg_max_res_ns` | MaxResidenceTime in ns |
| `cfg_group` | scheduler group id |
| `cfg_ats_en` | bit per class, 1 = ATS shaped (static input) |

Example: CIR = 100 Mbit/s -> 80 ns per byte; CBS = 1500 B -> EmptyToFullDuration = 120 us.

---

## 7. Phase 1 simulation: how to run and verified results

### Running in Vivado
1. Open `ATS_RP.xpr`. Simulation top = `tb_ats_top`.
2. Run Simulation -> Run Behavioral Simulation.
3. Tcl Console: `run all` **once**. The testbench ends with `$finish` at 1100.005 us.
   Typing `run all` again after `$finish` resumes past the end.
4. `ats_results.csv` is written to `ATS_RP.sim/sim_1/behav/xsim/` (one row per frame, for plots).

Command-line alternative (Icarus): `iverilog -g2005 -o ats.vvp <all .v files> && vvp ats.vvp`.

### Testbench scenario (`tb_ats_top.v`)
1 GHz clock, egress link 1 Gbit/s, classes 3 and 2 are ATS, classes 1 and 0 are strict priority only.
All buckets start full. Every frame arrives at a chosen exact time, so all expected values are
hand-calculated (see the comments in the testbench).

| Test | Concept | Frames |
|---|---|---|
| 1 | Token bucket shaping (100 Mbit/s, CBS 1500 B) + unshaped frame overtaking | 1-5 |
| 2 | Scheduler group / interleaved regulator (GroupEligibilityTime) | 6-8 |
| 3 | MaxResidenceTime discard (50 us); dropped frames use no tokens | 9-13 |
| 4 | Strict priority on a busy link; eligible is not transmitted; no pre-emption | 14-17 |
| 5 | Burst after idle: bucket refills to CBS | 18-22 |

Flow configuration (same in Phase 2): flow 0 (100 Mbit/s, group 0), flows 4/5 (100 Mbit/s, shared
group 2), flow 7 (100 Mbit/s, MaxResidenceTime 50 us, group 4), flow 8 (200 Mbit/s, group 5);
CBS 1500 B everywhere; flows 1, 9, 10 are in non-ATS classes.

The console prints, per frame, the tokens in the bucket and the three terms of the `max()`, e.g.
```
   108.000 us  ARRIVE frame 2 (flow 0, class 3, 1000 B)
              tokens 600 B | max(arrival 108.000, group 100.000, bucket 140.000) = 140.000 us
              eligible at 140.000 us (held 32.000 us)
```
Negative tokens mean tokens already promised to earlier frames that are still held.

### Verified result (Vivado 2022.1 xsim, identical in Icarus)

```
 id flow cls  len |  arrival   eligible     held | tx start    tx end   latency | check
  1   0   3  1000 |   100.000    100.000    0.000 |   100.003   108.003     8.003 | PASS
  2   0   3  1000 |   108.000    140.000   32.000 |   140.003   148.003    40.003 | PASS
  3   0   3  1000 |   116.000    220.000  104.000 |   220.000   228.000   112.000 | PASS
  4   0   3  1000 |   124.000    300.000  176.000 |   300.000   308.000   184.000 | PASS
  5   1   0  1000 |   132.000    132.000    0.000 |   132.003   140.003     8.003 | PASS
  6   4   2  1000 |   400.000    400.000    0.000 |   400.003   408.003     8.003 | PASS
  7   4   2  1000 |   408.000    440.000   32.000 |   440.000   448.000    40.000 | PASS
  8   5   2  1000 |   416.000    440.000   24.000 |   448.000   456.000    40.000 | PASS
  9   7   3  1000 |   600.000    600.000    0.000 |   600.003   608.003     8.003 | PASS
 10   7   3  1000 |   608.000    640.000   32.000 |   640.000   648.000    40.000 | PASS
 11   7   3  1000 |   616.000  ( 720.000)        - |        -- dropped --          | PASS
 12   7   3  1000 |   624.000  ( 720.000)        - |        -- dropped --          | PASS
 13   7   3  1000 |   700.000    720.000   20.000 |   720.000   728.000    28.000 | PASS
 14   9   0  1500 |   800.000    800.000    0.000 |   800.003   812.003    12.003 | PASS
 15   9   0  1500 |   802.000    802.000    0.000 |   832.003   844.003    42.003 | PASS
 16  10   1  1000 |   804.000    804.000    0.000 |   824.003   832.003    28.003 | PASS
 17   8   3  1500 |   806.000    806.000    0.000 |   812.003   824.003    18.003 | PASS
 18   0   3   500 |  1000.000   1000.000    0.000 |  1000.003  1004.003     4.003 | PASS
 19   0   3   500 |  1004.000   1004.000    0.000 |  1004.003  1008.003     4.003 | PASS
 20   0   3   500 |  1008.000   1008.000    0.000 |  1008.003  1012.003     4.003 | PASS
 21   0   3   500 |  1012.000   1040.000   28.000 |  1040.000  1044.000    32.000 | PASS
 22   0   3   500 |  1016.000   1080.000   64.000 |  1080.000  1084.000    68.000 | PASS
 frames sent 20, dropped (MaxResidenceTime) 2, queue overflow 0
 ALL 22 CHECKS PASSED
```

Notes:
- Frames that are eligible on arrival start 3 ns later: the model's pipeline is 3 clocks
  (ingress -> scheduler -> queue -> tx). The check allows this `PROC_DELAY_NS = 3`.
- Latency = tx end - arrival, so it includes the 8 us (1000 B) or 12 us (1500 B) transmission time.

### Waveform tips
Useful signals: `dut/now_ns`, `in_valid`, `dut/u_scheduler/res_valid`, `res_elig`, `res_drop`,
`res_bucket_empty`, `tx_valid`, `tx_id`, `link_busy`, `dut/g_class[3].u_queue/count`.
Set time signals to **Unsigned Decimal** (`res_bucket_empty`, `res_sched_elig`, `res_group_elig`
to **Signed Decimal**).

---

## 8. Phase 1 simplifications, and how Phase 2 handles each one

| # | Phase 1 simplification | Phase 2 |
|---|---|---|
| 1 | Frames are descriptors, no payload | Real AXI-Stream frames (64-bit beats, tkeep, tlast) stored in BRAM |
| 2 | Division by CIR and link rate, one-clock scheduler | Q16.16 ns-per-byte from software, multiply (2 DSPs), 6-clock FSM |
| 3 | 1 GHz / 1 ns tick | 100 MHz / 10 ns tick (pl_clk0) |
| 4 | Store-and-forward arrival | Same (arrival = last beat) |
| 5 | Flow and class given directly | From a test header in the first beat (AXI DMA has no tuser); `HDR_MODE = 0` keeps tuser for a future MAC |
| 6 | Local free-running time | Same (ATS needs no gPTP) |
| 7 | No ProcessingMaxDelay, 3 ns model pipeline | Real pipeline of 10 clocks (100 ns), measured |
| 8 | 1 port, 4 classes, 16 flows, 8 groups, FIFO per class | Same |
| 9 | Link model without preamble/IFG | Link model with optional `LINK_OVH_BYTES = 20` |

---

# PART B: Phase 2 (Kria KR260)

## 9. Phase 2 synthesizable core (`phase2_fpga_rtl_backup/`)

### 9.1 Architecture

```
 s_axis --> ats_ingress --(beats)--> data FIFO[class] (BRAM, 16 KB) ----------> ats_tx_select --> m_axis
   (DMA)       |  ArrivalTime, header parse,                           ^         strict priority,
               |  length framing, release pacer                        |         1 Gbit/s link model
               +--(flow,class,len,arrival)--> ats_scheduler --> desc FIFO[class] (LUTRAM)
                                              EligibilityTime/drop             +--> ev_* (one record per frame:
                                                                                     arrival, elig, tx start/end)
```

| File | Role |
|---|---|
| `ats_top.v` | Core top; cfg/status/event ports (the AXI-Lite wrapper `ats_axi.v` is the next step) |
| `ats_timer.v` | `now_ns`, +10 ns per clock |
| `ats_ingress.v` | Header mode (class/flow/length from beat 0), length-based framing, ArrivalTime, release-time pacer, backpressure |
| `ats_scheduler.v` | 802.1Qcr algorithm, Q16.16, bucket starts full, unconfigured flows bypass, config in LUTRAM |
| `ats_sync_fifo.v` | FWFT FIFO with registered read (maps to BRAM or LUTRAM) |
| `ats_tx_select.v` | Eligibility gate, strict priority, link model, per-frame event record |
| `tb_ats_top.v` | Self-checking testbench: Phase 1 scenario (hand-calculated values) + random stress test |
| `clk_freq.xdc` | 100 MHz, only for an out-of-context synthesis of `ats_top` |

Key parameters of `ats_top`: `DATA_W 64`, `CLK_PERIOD_NS 10`, `TS_W 64`, `FLOW_W 4`, `GROUP_W 3`,
`CLASS_W 2`, `RATE_W 32 / FRAC_BITS 16` (Q16.16), `DATA_DEPTH 2048` beats/class, `DESC_DEPTH 64`,
`HDR_MODE 1`, `LINK_OVH_BYTES 0`.

Test header (first 8 bytes of each frame, little-endian): `[15:0]` length, `[23:16]` flow,
`[31:24]` class, `[63:32]` release time in ns after PACE_START. Beat 1 carries the sequence number.

Rules that the RTL, the testbench and the Python software all follow, so their results match bit for bit:
`ns_per_byte_q = ceil(8000 * 2^16 / CIR_Mbps)`, `EmptyToFull = (CBS * q) >> 16`,
`LengthRecovery = (len * q) >> 16`, all times in integer ns.

### 9.2 Review of the old Phase 2 RTL (2026-11-10): what was fixed

1. Class/flow came from `tuser`, but the AXI DMA has none → header mode.
2. DMA simple mode gives `tlast` only at the end of a transfer → framing by header length.
3. Bucket started empty → starts full on configuration.
4. Unconfigured flows were shaped and used group 0 → they now bypass.
5. Config write could be overwritten by a same-cycle commit → config wins.
6. Asynchronous-read FIFO could not use BRAM → registered-read FWFT FIFO.
7. Q32.16 → Q16.16 (2 DSPs); config arrays in LUTRAM instead of about 2.7k flip-flops.
8. No egress link model, no way to read times on the board → link model + event record + pacer.
9. 8 ns vs 10 ns clock mismatch, missing `timescale` (xsim error) → 100 MHz everywhere, `timescale` added.

Full table with the effects of each problem: `README_PHASE2_PLAN.md` section 2.1.

### 9.3 Phase 2 simulation result (Vivado 2022.1 xsim and Icarus, identical)

Run: `iverilog -g2005 -o ats.vvp phase2_fpga_rtl_backup/*.v && vvp ats.vvp`

The testbench acts as the AXI DMA: all frames go out in one transfer, the 100 MHz clock is used,
and the pacer makes every arrival land exactly on the Phase 1 arrival time.
- **All 22 eligibility times and both drops are identical to Phase 1** (hand-calculated values).
- tx start is 10-100 ns after Phase 1 because of the real 10-clock pipeline.
- Stress test (60 random frames, burst, random output backpressure): every frame came out once or was dropped,
  payload intact, FIFO order kept, never sent before its eligibility time → `ALL CHECKS PASSED`.
- Mutation check: a deliberately broken scheduler is detected (frame 8 fails).

The full table is in `README_PHASE2_PLAN.md` section 2.3.

---

## 10. Phase 2 plan (summary; the details are in README_PHASE2_PLAN.md)

### 10.1 Hardware set-up
- KR260 kit: board, 12 V adapter (J12), microSD (Ubuntu 22.04 + Kria-PYNQ), micro-USB cable to **J4**
  (UART console + JTAG), Ethernet cable.
- **Ethernet: one cable in J10C** ("Ethernet 1 (PS)", RGMII). UG1092 states that J10C is the primary
  Linux Ethernet interface and the port used by the recovery tool. Connect it to a router (board gets DHCP/internet)
  or directly to the laptop (static IPs).
  J10D (PS, SGMII) is not needed. J10A/J10B (PL) are only for the optional real-Ethernet stage
  (they need a MAC in the PL), which would need 2-3 cables.
- `kr260-dp` is loaded at boot → run `sudo xmutil unloadapp` before loading the ATS overlay.

### 10.2 Board architecture

```
 PS (Linux + PYNQ) --HPM0 AXI-Lite--> ats_axi_0 (registers + event FIFO + ats_top)
 PS DDR --HP0--> AXI DMA MM2S --AXIS--> ats_axi_0 --AXIS--> internal sink or AXI DMA S2MM --> DDR
 pl_clk0 = 100 MHz
```
Python builds one buffer with all test frames, configures the flows, starts one DMA transfer and
writes PACE_START. Afterwards it reads one hardware event per frame (arrival, eligibility, tx start/end)
and compares them with a Python golden model.

### 10.3 Milestones and Measured Hardware Summary

| # | Milestone | Status | Summary / Measured Result |
|---|---|---|---|
| M0 | Reviewed RTL simulates | **Done (2026-11-10)** | `ALL CHECKS PASSED` in Vivado 2022.1 xsim and Icarus |
| M1 | New project `ATS_KR260` (KR260 board part), RTL sim | **Done (2026-11-11)** | Same 22-frame table in xsim on `xck26-sfvc784-2LV-c` |
| M2 | AXI-Lite wrapper `ats_axi.v` + `tb_ats_axi.v` | **Done (2026-11-11)** | `ALL WRAPPER CHECKS PASSED` (T1–T5) |
| M3 | Package the IP | **Done (2026-11-11)** | "ATS 802.1Qcr" (`user.org:user:ats_axi:1.0`) in IP Catalog |
| M4 | Block design (PS + AXI DMA + ATS) + bitstream | **Done (2026-11-11)** | WNS = **+3.855 ns**, WHS = **+0.012 ns**, WPWS = **+3.500 ns**, 0 failing endpoints @ 100 MHz ($f_{\max} \approx 162.7\text{ MHz}$); Total Power = **2.789 W** ($T_J = 31.5\,^\circ\text{C}$) |
| M5 | Overlay on the board (PYNQ) | **Done (2026-11-11)** | `ID = 0x41545302`, `CTRL = 0x1020c`, `LINK = 8`, `STATUS = 0x12`, `pl_clk0 = 99.999 MHz` |
| M6 | Phase 1 scenario on hardware (E1) | **Done (2026-11-11)** | Hardware table = simulation table (`RX=22, TX=20, DROP=2`, `E1 RESULT: ALL PASS`, `sw/results/e1_hw.csv`) |
| M7 | Experiments E2–E8 + plots | **Done (2026-11-12)** | All 31 runs across E2–E8 pass with **0 golden-model mismatches**; CSVs/JSONs in `sw/results/` and PDF/PNG figures in `sw/results/figures/` |
| M8a | S2MM end-to-end datapath check (`OUT_SINK=0`) | **Done (2026-11-12)** | `sw/run_s2mm.py` → `ALL PASS` (`T1`: 64..1504 B bit-exact payload match; `T2`: shaped/priority order `[1, 6, 2, 5]` on S2MM, dropped frames `[3, 4]` suppressed) |
| M8b | Optional: Vivado System ILA capture | **Next (tomorrow)** | Capture on-chip `s_axis` / `m_axis` waveforms over J4 JTAG, then generate final report & presentation |

#### Post-Implementation Resource Breakdown on Kria KR260 (`xck26-sfvc784-2LV-c`)

| Instance | Module / IP | CLB LUTs (117,120) | LUT Logic | LUTRAM (57,600) | CLB FFs (234,240) | BRAM 36Kb (144) | DSP48E2 (1,248) |
|---|---|---:|---:|---:|---:|---:|---:|
| **`ats_kr260_wrapper`** | **Total System Overlay** | **8,971 (7.66%)** | **7,441** | **1,530 (2.66%)** | **12,316 (5.26%)** | **32.5 (22.57%)** | **3 (0.24%)** |
| └─ **`ats_axi_0`** | **ATS 802.1Qcr Custom IP** | **3,754 (3.21%)** | **3,066** | **688 (1.19%)** | **4,465 (1.91%)** | **29.5 (20.49%)** | **3 (0.24%)** |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_core` | `ats_top` (shaper core + 4×16 KB FIFOs) | 3,418 (2.92%) | 2,730 | 688 (1.19%) | 4,135 (1.77%) | 18.0 (12.50%) | 3 (0.24%) |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_ev_fifo` | `ats_sync_fifo` (1024×403b event FIFO) | 236 (0.20%) | 236 | 0 (0.00%) | 23 (0.01%) | 11.5 (7.99%) | 0 (0.00%) |
| &nbsp;&nbsp;&nbsp;&nbsp;└─ *(AXI-Lite)* | `ats_axi` registers & read mux | 100 (0.09%) | 100 | 0 (0.00%) | 307 (0.13%) | 0.0 (0.00%) | 0 (0.00%) |
| └─ `axi_dma_0` | AXI Direct Memory Access | 1,695 (1.45%) | 1,567 | 128 (0.22%) | 2,471 (1.05%) | 3.0 (2.08%) | 0 (0.00%) |
| └─ `axi_smc` | HP0 SmartConnect | 2,182 (1.86%) | 1,558 | 624 (1.08%) | 3,881 (1.66%) | 0.0 (0.00%) | 0 (0.00%) |
| └─ `ps8_0_axi_periph` | HPM0 AXI Interconnect | 1,328 (1.13%) | 1,239 | 89 (0.15%) | 1,466 (0.63%) | 0.0 (0.00%) | 0 (0.00%) |
| └─ `rst_ps8_0_99M` | Processor System Reset | 15 (0.01%) | 14 | 1 (0.00%) | 33 (0.01%) | 0.0 (0.00%) | 0 (0.00%) |

### 10.4 Phase 1 optional extensions (if time allows)
- Plot `ats_results.csv` (eligibility vs arrival, latency per frame, cumulative bytes vs CIR*t + CBS).

---

## 11. Reference papers used

1. A. Ben Ahmed, T. Hirofuchi, T. Fukai, "Hardware design and Evaluation of an FPGA-based
   Network Switch Supporting Asynchronous Traffic Shaping for TSN", IEEE Access, 2024
   (DOI 10.1109/ACCESS.2024.3451448). Full 4-port 1G switch on KC705; ATS on TC6/TC7;
   16 flows/port/priority; PMD 50 us; ATS path 97.8 us vs strict priority 49.2 us for 1500 B;
   BRAM 92.81% used. Main architectural reference for this design.
2. Z. Zhou, M. S. Berger, Y. Yan, "Mapping TSN Traffic Scheduling and Shaping to FPGA-Based
   Architecture", IEEE Access, 2020 (DOI 10.1109/ACCESS.2020.3043887). ATS entity only
   (stream gate, data/info buffers, scheduler, transmission selector) on Stratix V;
   resource/Fmax study vs strict priority; no latency measurements.
3. Z. Zhou, M. S. Berger, S. R. Ruepp, Y. Yan, "Insight into the IEEE 802.1Qcr Asynchronous
   Traffic Shaping in Time Sensitive Network", ASTESJ, 2019 (DOI 10.25046/aj040128).
   Simulation (Riverbed) of LRQ, TBE and Paternoster; explains UBS origins of ATS.
4. AMD, "Kria KR260 Robotics Starter Kit User Guide", UG1092 v1.1, 2024 (interfaces, Ethernet
   jacks J10A-J10D, boot firmware, `xmutil`, Vivado board flow).

---

## 12. Notes for an agent working with this user

- Explain concepts **slowly, one piece at a time, in plain language** when a topic is new.
- For new technical work the user often prefers to **attempt the code/derivation first**,
  then have it reviewed and optimized; ask before writing a full implementation unless
  explicitly requested.
- When writing HDL, deliver **only the requested files** (no Python reference models or
  unrequested extra files).
- Keep to **Verilog-2001** and Vivado 2022.1 unless told otherwise.
- **Phase 1 is frozen** (it is the basis of the mid-semester report): do not change `ATS_RP.xpr`
  or its sources. Phase 2 work starts from `phase2_fpga_rtl_backup/` in new projects under
  `D:/Vivado_projects/ATS_KR260/`.
- If the Phase 2 core is changed, re-run its `tb_ats_top.v`; the 22 eligibility times must not change.
- The user runs synthesis/implementation themselves; follow `README_PHASE2_PLAN.md` step by step
  and use its milestones (M1...M8) to report progress.
