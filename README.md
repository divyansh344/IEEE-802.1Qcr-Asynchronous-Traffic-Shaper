# Asynchronous Traffic Shaper (IEEE 802.1Qcr): Simulation (Phase 1) and FPGA (Phase 2)

Standard ("normal") Asynchronous Traffic Shaper for Time-Sensitive Networking (TSN),
written in **plain Verilog-2001** for **AMD/Xilinx Vivado**.

This README is the hand-off document for anyone (human or AI agent) continuing the work.
It records what exists, how it works, what has been verified, and what comes next.

---

## 1. Status at a glance

The project is split into two phases:

| Phase | Goal | Status |
|---|---|---|
| **Phase 1: simulation** | Understand and report the 802.1Qcr ATS algorithm with a behavioural Verilog model in Vivado xsim | **Done.** All 22 self-checks pass in Vivado 2022.1 xsim and Icarus Verilog |
| **Phase 2: FPGA** | Synthesizable design on the **Kria KR260** board | Not started. The earlier FPGA-oriented RTL is kept in `phase2_fpga_rtl_backup/` as a starting point |

Vivado project: `D:/Vivado_projects/ATS_RP/ATS_RP.xpr` (Vivado 2022.1).
The project part is still `xc7z020` (ZedBoard). That does not matter for simulation; change it to the
KR260 part in Phase 2. **Do not run synthesis in Phase 1**: the Phase 1 code uses `/` and other
simulation-only constructs (see section 8).

---

## 2. Project goal and scope decisions

- Goal: build a **standard 802.1Qcr ATS**, not a research-novelty variant.
- A research-topic route (cut-through/low-latency ATS, many-flow scaling, LRQ vs TBE vs
  Paternoster hardware comparison) was explored from three papers and then **explicitly
  dropped**. Do not steer back to it unless the user asks.
- Language: **Verilog-2001**, Vivado xsim.
- **Phase 1 (current)** is purely for learning and reporting. The model therefore favours clarity over
  hardware cost: frames are descriptors (no payload), the scheduler works in one clock with real
  units (Mbit/s, bytes, ns), the clock is 1 GHz so 1 tick = 1 ns, and the egress link is modelled
  at 1 Gbit/s so latencies are realistic.
- The earlier FPGA-oriented version (AXI-Stream data path, 64-bit beats, Q32.16 fixed point,
  6-cycle pipelined scheduler, 125 MHz) was moved to `phase2_fpga_rtl_backup/`.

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

Algorithm (IEEE 802.1Q-2022 ProcessFrame), implemented exactly in `ats_scheduler.v`:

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
`phase2_fpga_rtl_backup/` (not part of the Vivado project) holds the previous FPGA-oriented files.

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

## 6. Module details

### `ats_scheduler.v`
- Configuration per flow in natural units: `cfg_cir_mbps`, `cfg_cbs_bytes`, `cfg_max_res_ns`, `cfg_group`.
  Durations are computed directly: 1 byte at R Mbit/s = 8000/R ns (integer division, truncated to ns).
- Times are **signed**, so a bucket can start **full**: on `cfg_we`,
  `BucketEmptyTime = now - CBS/CIR` (this fixes the old "bucket starts empty" limitation).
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

## 7. Simulation: how to run and verified results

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

## 8. Phase 1 simplifications (to revisit in Phase 2)

1. **Frames are descriptors**, no payload; no Ethernet/AXI-Stream data path.
2. **Simulation-only arithmetic**: direct division by CIR and by the link rate; one-cycle scheduler.
   Phase 2 needs precomputed ns-per-byte (fixed point) and a pipelined scheduler, as in the backup RTL.
3. **1 GHz / 1 ns tick** for exact timestamps. Phase 2 will use the real fabric clock (e.g. 125 MHz, 8 ns).
4. **Store-and-forward** arrival (frame end), as in the standard.
5. Flow and class are given directly (no stream identification / VLAN PCP parsing).
6. Local free-running time, not gPTP synchronised (ATS does not require it).
7. No ProcessingMaxDelay term; the 3 ns model pipeline is reported instead.
8. One egress port, 4 classes, 16 flows, 8 groups; per-class FIFO queues
   (head-of-line blocking within a class).
9. Link model has no preamble/IFG overhead (20 B per frame on real Ethernet).

---

## 9. Next steps

Phase 1 (optional extensions for the report):
- Plot `ats_results.csv` (eligibility vs arrival, latency per frame, cumulative bytes vs CIR*t + CBS).
- More scenarios: several flows of different rates in one class, random traffic, queue overflow.

Phase 2 (Kria KR260):
1. Start from `phase2_fpga_rtl_backup/` (AXI-Stream, fixed point, pipelined scheduler) and port the
   Phase 1 improvements (bucket starts full, link-rate-aware transmission).
2. Change the project part to the KR260 (K26 SOM) and add proper clock constraints
   (the current `clk_freq.xdc` says 10 ns while the backup RTL assumed 8 ns).
3. Synthesis + implementation, timing and utilization report.
4. Hardware: in-fabric traffic generator + ILA, then the KR260 Ethernet ports.

---

## 10. Reference papers used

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

---

## 11. Notes for an agent working with this user

- Explain concepts **slowly, one piece at a time, in plain language** when a topic is new.
- For new technical work the user often prefers to **attempt the code/derivation first**,
  then have it reviewed and optimized; ask before writing a full implementation unless
  explicitly requested.
- When writing HDL, deliver **only the requested files** (no Python reference models or
  unrequested extra files).
- Keep to **Verilog-2001** and Vivado unless told otherwise.
- The project runs in **two phases**: Phase 1 = simulation-only model for learning/reporting
  (current files), Phase 2 = Kria KR260 implementation (start from `phase2_fpga_rtl_backup/`).
