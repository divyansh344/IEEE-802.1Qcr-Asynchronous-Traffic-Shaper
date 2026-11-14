# Phase 2 FPGA Implementation: Complete Statistics & Hardware Results Reference

**Target Platform:** AMD Kria KR260 Robotics Starter Kit (`xck26-sfvc784-2LV-c`, Zynq UltraScale+ MPSoC)  
**Tool & Clock:** AMD/Xilinx Vivado 2022.1, `pl_clk0 = 100 MHz` ($10\text{ ns}$ period, measured `99.999 MHz` via PYNQ)  
**Verification Date:** 2026-11-11 / 2026-11-12  

This document consolidates every post-implementation hardware statistic, experimental result table (`E1`–`E8` + `S2MM`), figure path, and file inventory from Phase 2 so that updating the final LaTeX report (`main.tex`) and presentation slides requires no re-parsing of raw logs.

---

## 1. Vivado Post-Implementation Hardware Statistics (Step D)

### 1.1 Timing Summary (`pl_clk0 = 100.0 MHz`, $T_{\text{clk}} = 10.000\text{ ns}$)

| Timing Check | Worst Slack | Total Negative Slack | Failing Endpoints | Total Endpoints | Implied Performance |
|---|---:|---:|---:|---:|---|
| **Setup (Max Delay)** | **WNS = +3.855 ns** | **TNS = 0.000 ns** | **0** | 48,644 | $T_{\text{crit}} = 6.145\text{ ns} \implies f_{\max} \approx \mathbf{162.7\text{ MHz}}$ |
| **Hold (Min Delay)** | **WHS = +0.012 ns** | **THS = 0.000 ns** | **0** | 48,644 | All hold constraints met |
| **Pulse Width** | **WPWS = +3.500 ns** | **TPWS = 0.000 ns** | **0** | 14,732 | All BRAM/DSP/clock pulse widths met |

-At $f_{\max} = 162.7\text{ MHz}$, the 64-bit AXI4-Stream bus peak bandwidth scales from $6.40\text{ Gbit/s}$ (at $100\text{ MHz}$) to **$10.41\text{ Gbit/s}$**, and the 6-cycle ATS scheduler processes up to **$27.1\text{ million frames/s}$** ($\sim 18.2\times$ the 1 Gbit/s minimum-size 64 B frame rate of $1.488\text{ Mpps}$).

### 1.2 On-Chip Power & Thermal Summary

| Metric | Measured Value | Notes |
|---|---|---|
| **Total On-Chip Power** | **2.789 W** | Dominated by Zynq UltraScale+ Processing System (`PS8`) |
| **Junction Temperature ($T_J$)** | **31.5 °C** | Ambient $25.0\,^\circ\text{C}$ |
| **Thermal Margin** | **53.5 °C (22.8 W)** | Max $T_J = 85.0\,^\circ\text{C}$ |
| **Effective $\theta_{\text{JA}}$** | **2.3 °C/W** | Medium confidence level; 0 W off-chip |

### 1.3 Post-Implementation Hierarchical Resource Utilization (`xck26-sfvc784-2LV-c`)

| Hierarchy Instance | Module / Role | CLB LUTs (117,120) | LUT as Logic (117,120) | LUT as Memory (57,600) | CLB Registers / FFs (234,240) | CARRY8 (14,640) | F7 / F8 Muxes | CLBs (14,640) | BRAM 36Kb (144) | DSP48E2 (1,248) | BUFG (352) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`ats_kr260_wrapper`** | **Full System Overlay** | **8,971 (7.66%)** | **7,441 (6.35%)** | **1,530 (2.66%)** | **12,316 (5.26%)** | **209** | **242 / 64** | **1,986** | **32.5 (22.57%)** | **3 (0.24%)** | **2** |
| └─ **`ats_axi_0` (`inst`)** | **ATS 802.1Qcr Custom IP** | **3,754 (3.21%)** | **3,066 (2.62%)** | **688 (1.19%)** | **4,465 (1.91%)** | **169** | **235 / 64** | **921** | **29.5 (20.49%)** | **3 (0.24%)** | **1** |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_core` | `ats_top` (802.1Qcr core + 4×16 KB FIFOs) | 3,418 (2.92%) | 2,730 (2.33%) | 688 (1.19%) | 4,135 (1.77%) | 161 | 193 / 64 | 881 | 18.0 (12.50%) | 3 (0.24%) | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_ev_fifo` | `ats_sync_fifo` (1024×403b event FIFO) | 236 (0.20%) | 236 (0.20%) | 0 (0.00%) | 23 (0.01%) | 4 | 42 / 0 | 74 | 11.5 (7.99%) | 0 (0.00%) | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;└─ *(AXI-Lite glue)* | `ats_axi` control/status regs & read mux | 100 (0.09%) | 100 (0.09%) | 0 (0.00%) | 307 (0.13%) | 4 | 0 / 0 | — | 0.0 (0.00%) | 0 (0.00%) | 1 |
| └─ `axi_dma_0` | AXI Direct Memory Access (64-bit MM2S/S2MM) | 1,695 (1.45%) | 1,567 (1.34%) | 128 (0.22%) | 2,471 (1.05%) | 32 | 5 / 0 | 379 | 3.0 (2.08%) | 0 (0.00%) | 0 |
| └─ `axi_smc` | AXI SmartConnect (to PS `S_AXI_HP0_FPD`) | 2,182 (1.86%) | 1,558 (1.33%) | 624 (1.08%) | 3,881 (1.66%) | 0 | 0 / 0 | 476 | 0.0 (0.00%) | 0 (0.00%) | 0 |
| └─ `ps8_0_axi_periph` | AXI Interconnect (from PS `M_AXI_HPM0_FPD`) | 1,328 (1.13%) | 1,239 (1.06%) | 89 (0.15%) | 1,466 (0.63%) | 8 | 2 / 0 | 278 | 0.0 (0.00%) | 0 (0.00%) | 0 |
| └─ `rst_ps8_0_99M` | Processor System Reset (`proc_sys_reset`) | 15 (0.01%) | 14 (0.01%) | 1 (0.00%) | 33 (0.01%) | 0 | 0 / 0 | 7 | 0.0 (0.00%) | 0 (0.00%) | 0 |

**Key Architectural Observations for the Report:**
1. **Pure ATS Core Footprint (`u_core : ats_top`):** Only **3,418 LUTs (2.92%)**, **4,135 FFs (1.77%)**, **18 BRAM36 (12.50%)**, and **3 DSP48E2 slices (0.24%)** — small enough that a 4-port or 8-port TSN switch fits comfortably on a single K26 SOM.
2. **Memory Inference Verification:**
   - The four per-class data FIFOs ($2048 \times 73\text{ bits} = 16\text{ KB}$ each, `RAM_STYLE = "block"`) map cleanly to **18 BRAM36 tiles** ($4.5\text{ BRAM36}$ per traffic class).
   - The four per-class descriptor FIFOs ($64 \times 129\text{ bits}$, `RAM_STYLE = "distributed"`) and the 16-flow configuration tables (`ns_per_byte`, `empty_to_full`, `max_res`, `group_of`) map to **688 LUTRAMs**, saving ~2,700 flip-flops.
   - The hardware telemetry event FIFO ($1024 \times 403\text{ bits}$, `RAM_STYLE = "block"`) uses **11.5 BRAM36 tiles** and only 236 LUTs.
3. **DSP Utilization:** Exactly **2 DSP48E2** slices implement the $16 \times 32$-bit Q16.16 multiplication `LengthRecoveryDuration = (r_len * r_rate) >> 16` in `ats_scheduler.v`, and **1 DSP48E2** slice implements the $17 \times 8$-bit link serialization duration `wire_bytes * cfg_link_ns_per_byte` in `ats_tx_select.v`.

---

## 2. Measured Hardware Experiment Results (`E1`–`E8` and `S2MM`)

### 2.1 Experiment E1: Phase 1 22-Frame Scenario on KR260 Hardware (`sw/results/e1_hw.csv`)
- **Figure:** `report_figures/E1_hw_timeline.pdf` (and `.png`)
- **Hardware Counters:** `RX = 22, TX = 20, DROP = 2, EV_LOST = 0` (`E1 RESULT: ALL PASS`)
- **Comparison Table (Phase 1 Behavioral Model vs. Phase 2 xsim vs. KR260 FPGA Hardware, in transmission order):**

| Seq ID | Flow | Class | Len (B) | Arrival ($\mu$s) | Phase 1 Elig. ($\mu$s) | KR260 HW Elig. ($\mu$s) | Held ($\mu$s) | Phase 1 TX Start ($\mu$s) | Phase 2 xsim TX Start ($\mu$s) | KR260 HW TX Start ($\mu$s) | KR260 HW TX End ($\mu$s) | Status |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| 1 | 0 | 3 | 1000 | 100.000 | 100.000 | **100.000** | 0.000 | 100.003 | 100.100 | **100.100** | **108.100** | PASS |
| 5 | 1 | 0 | 1000 | 132.000 | 132.000 | **132.000** | 0.000 | 132.003 | 132.050 | **132.050** | **140.050** | PASS |
| 2 | 0 | 3 | 1000 | 108.000 | 140.000 | **140.000** | 32.000 | 140.003 | 140.060 | **140.060** | **148.060** | PASS |
| 3 | 0 | 3 | 1000 | 116.000 | 220.000 | **220.000** | 104.000 | 220.000 | 220.010 | **220.010** | **228.010** | PASS |
| 4 | 0 | 3 | 1000 | 124.000 | 300.000 | **300.000** | 176.000 | 300.000 | 300.010 | **300.010** | **308.010** | PASS |
| 6 | 4 | 2 | 1000 | 400.000 | 400.000 | **400.000** | 0.000 | 400.003 | 400.100 | **400.100** | **408.100** | PASS |
| 7 | 4 | 2 | 1000 | 408.000 | 440.000 | **440.000** | 32.000 | 440.000 | 440.010 | **440.010** | **448.010** | PASS |
| 8 | 5 | 2 | 1000 | 416.000 | 440.000 | **440.000** | 24.000 | 448.000 | 448.020 | **448.020** | **456.020** | PASS |
| 9 | 7 | 3 | 1000 | 600.000 | 600.000 | **600.000** | 0.000 | 600.003 | 600.100 | **600.100** | **608.100** | PASS |
| 10 | 7 | 3 | 1000 | 608.000 | 640.000 | **640.000** | 32.000 | 640.000 | 640.010 | **640.010** | **648.010** | PASS |
| 11 | 7 | 3 | 1000 | 616.000 | (720.000) | **(720.000)** | — | Dropped | Dropped | **Dropped** | — | PASS |
| 12 | 7 | 3 | 1000 | 624.000 | (720.000) | **(720.000)** | — | Dropped | Dropped | **Dropped** | — | PASS |
| 13 | 7 | 3 | 1000 | 700.000 | 720.000 | **720.000** | 20.000 | 720.000 | 720.010 | **720.010** | **728.010** | PASS |
| 14 | 9 | 0 | 1500 | 800.000 | 800.000 | **800.000** | 0.000 | 800.003 | 800.050 | **800.050** | **812.050** | PASS |
| 17 | 8 | 3 | 1500 | 806.000 | 806.000 | **806.000** | 0.000 | 812.003 | 812.060 | **812.060** | **824.060** | PASS |
| 16 | 10 | 1 | 1000 | 804.000 | 804.000 | **804.000** | 0.000 | 824.003 | 824.070 | **824.070** | **832.070** | PASS |
| 15 | 9 | 0 | 1500 | 802.000 | 802.000 | **802.000** | 0.000 | 832.003 | 832.080 | **832.080** | **844.080** | PASS |
| 18 | 0 | 3 | 500 | 1000.000 | 1000.000 | **1000.000** | 0.000 | 1000.003 | 1000.100 | **1000.100** | **1004.100** | PASS |
| 19 | 0 | 3 | 500 | 1004.000 | 1004.000 | **1004.000** | 0.000 | 1004.003 | 1004.110 | **1004.110** | **1008.110** | PASS |
| 20 | 0 | 3 | 500 | 1008.000 | 1008.000 | **1008.000** | 0.000 | 1008.003 | 1008.120 | **1008.120** | **1012.120** | PASS |
| 21 | 0 | 3 | 500 | 1012.000 | 1040.000 | **1040.000** | 28.000 | 1040.000 | 1040.010 | **1040.010** | **1044.010** | PASS |
| 22 | 0 | 3 | 500 | 1016.000 | 1080.000 | **1080.000** | 64.000 | 1080.000 | 1080.010 | **1080.010** | **1084.010** | PASS |

---

### 2.2 Experiment E2: Token-Bucket Shaping Curve (`sw/results/E2_summary.json`)
- **Figure:** `report_figures/E2_shaping_curve.pdf`
- **Setup:** 50 × 1000 B burst on Flow 0 (Class 3, CIR = 100 Mbit/s), comparing $\text{CBS} = 1500\text{ B}$ vs. $\text{CBS} = 3000\text{ B}$.

| Run Name | CIR (Mbit/s) | CBS (B) | Frames | Immediate Burst Frames | Steady-State Gap (ns) | Expected Gap (ns) | Envelope Excess (B) | Golden Mismatches |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `E2_cbs1500` | 100 | 1500 | 50 | **1** (1000 B) | **80,000** | 80,000 | **0.0** | 0 |
| `E2_cbs3000` | 100 | 3000 | 50 | **3** (3000 B) | **80,000** | 80,000 | **0.0** | 0 |

---

### 2.3 Experiment E3: CIR / CBS Parametric Sweep (`sw/results/E3_summary.json`)
- **Figure:** `report_figures/E3_cir_cbs_sweep.pdf`
- **Setup:** 60 × 1000 B frames per run across $\text{CIR} \in \{50, 100, 200, 500\}\text{ Mbit/s}$ and $\text{CBS} \in \{1500, 3000, 6000\}\text{ B}$.

| Run Name | Configured CIR (Mbit/s) | Configured CBS (B) | Measured Rate (Mbit/s) | Rate Error (%) | Measured Burst (B) | Expected Burst $\lfloor\text{CBS}/1000\rfloor\cdot 1000$ (B) | Envelope Excess (B) | Mismatches |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `E3_cir50_cbs1500` | 50 | 1500 | **50.000** | **0.000%** | **1000** | 1000 | 0.0 | 0 |
| `E3_cir50_cbs3000` | 50 | 3000 | **50.000** | **0.000%** | **3000** | 3000 | 0.0 | 0 |
| `E3_cir50_cbs6000` | 50 | 6000 | **50.000** | **0.000%** | **6000** | 6000 | 0.0 | 0 |
| `E3_cir100_cbs1500` | 100 | 1500 | **100.000** | **0.000%** | **1000** | 1000 | 0.0 | 0 |
| `E3_cir100_cbs3000` | 100 | 3000 | **100.000** | **0.000%** | **3000** | 3000 | 0.0 | 0 |
| `E3_cir100_cbs6000` | 100 | 6000 | **100.000** | **0.000%** | **6000** | 6000 | 0.0 | 0 |
| `E3_cir200_cbs1500` | 200 | 1500 | **200.000** | **0.000%** | **1000** | 1000 | 0.0 | 0 |
| `E3_cir200_cbs3000` | 200 | 3000 | **200.000** | **0.000%** | **3000** | 3000 | 0.0 | 0 |
| `E3_cir200_cbs6000` | 200 | 6000 | **200.000** | **0.000%** | **6000** | 6000 | 0.0 | 0 |
| `E3_cir500_cbs1500` | 500 | 1500 | **500.000** | **0.000%** | **1000** | 1000 | 0.0 | 0 |
| `E3_cir500_cbs3000` | 500 | 3000 | **500.000** | **0.000%** | **3000** | 3000 | 0.0 | 0 |
| `E3_cir500_cbs6000` | 500 | 6000 | **500.000** | **0.000%** | **6000** | 6000 | 0.0 | 0 |

---

### 2.4 Experiment E4: MaxResidenceTime Sweep (`sw/results/E4_summary.json`)
- **Figure:** `report_figures/E4_maxres.pdf`
- **Setup:** 800 Poisson-arrival 1000 B frames per run on Flow 0 (CIR = 100 Mbit/s, CBS = 3000 B) under two offered loads: **90 Mbit/s** (bursty sub-rate traffic) and **150 Mbit/s** (sustained 1.5× overload).

| Offered Load | MaxResidenceTime ($\mu$s) | Frames | Dropped Frames | Drop Ratio (%) | Max Held Time of Sent Frames ($\mu$s) | Bound Satisfied ($\le \text{MaxRes}$) | Mismatches |
|---:|---:|---:|---:|---:|---:|---|---:|
| **90 Mbit/s** | 20 | 800 | 95 | **11.88%** | **19.810** | Yes ($\le 20\,\mu\text{s}$) | 0 |
| **90 Mbit/s** | 50 | 800 | 75 | **9.38%** | **49.630** | Yes ($\le 50\,\mu\text{s}$) | 0 |
| **90 Mbit/s** | 100 | 800 | 56 | **7.00%** | **99.720** | Yes ($\le 100\,\mu\text{s}$) | 0 |
| **90 Mbit/s** | 200 | 800 | 32 | **4.00%** | **192.010** | Yes ($\le 200\,\mu\text{s}$) | 0 |
| **90 Mbit/s** | 300 | 800 | 16 | **2.00%** | **299.430** | Yes ($\le 300\,\mu\text{s}$) | 0 |
| **90 Mbit/s** | 500 | 800 | 5 | **0.63%** | **495.670** | Yes ($\le 500\,\mu\text{s}$) | 0 |
| **150 Mbit/s** | 20 | 800 | 254 | **31.75%** | **19.670** | Yes ($\le 20\,\mu\text{s}$) | 0 |
| **150 Mbit/s** | 50 | 800 | 249 | **31.13%** | **49.580** | Yes ($\le 50\,\mu\text{s}$) | 0 |
| **150 Mbit/s** | 100 | 800 | 238 | **29.75%** | **99.620** | Yes ($\le 100\,\mu\text{s}$) | 0 |
| **150 Mbit/s** | 200 | 800 | 231 | **28.88%** | **199.980** | Yes ($\le 200\,\mu\text{s}$) | 0 |
| **150 Mbit/s** | 300 | 800 | 227 | **28.38%** | **299.900** | Yes ($\le 300\,\mu\text{s}$) | 0 |
| **150 Mbit/s** | 500 | 800 | 225 | **28.13%** | **499.820** | Yes ($\le 500\,\mu\text{s}$) | 0 |

---

### 2.5 Experiment E5: Scheduler Group Ordering (`sw/results/E5_summary.json`)
- **Figure:** `report_figures/E5_groups.pdf`
- **Setup:** 4 flows × 6 frames = 24 frames (1000 B each, CIR = 100 Mbit/s, CBS = 1500 B; Flows 0, 1 in Class 3 starting at 100/103 $\mu$s; Flows 2, 3 in Class 2 starting at 200/203 $\mu$s).

| Run Name | Group Assignment `[f0, f1, f2, f3]` | Eligibility Overtakes | TX Overtakes | Mean Held Flow 0 / 1 / 2 / 3 ($\mu$s) | Last Eligibility ($\mu$s) | Mismatches |
|---|---|---:|---:|---|---:|---:|
| `E5_same` | `[0, 0, 0, 0]` (all share Group 0) | **0** | **0** | 140.0 / 177.0 / 413.3 / 450.3 | **823.0** | 0 |
| `E5_mixed` | `[0, 1, 0, 1]` (two shared groups) | **1** | **0** | 140.0 / 140.0 / 413.3 / 413.3 | **823.0** | 0 |
| `E5_separate` | `[0, 1, 2, 3]` (independent groups) | **8** | **8** | 140.0 / 140.0 / 140.0 / 140.0 | **563.0** | 0 |

---

### 2.6 Experiment E6: Mixed Traffic Classes at High Load (`sw/results/E6_summary.json`)
- **Figure:** `report_figures/E6_latency_per_class.pdf`
- **Setup:** 816 Poisson frames over 5 ms across all 4 classes (aggregate egress link load = **749.0 Mbit/s** on the 1 Gbit/s link):
  - Class 3 (ATS Flow 0, 500 B, CIR = 200 Mbit/s, CBS = 3000 B, MaxRes = 300 $\mu$s, offered 300 Mbit/s)
  - Class 2 (ATS Flow 1, 1000 B, CIR = 100 Mbit/s, CBS = 3000 B, MaxRes = 300 $\mu$s, offered 100 Mbit/s)
  - Class 1 (Unshaped Flow 4, 64–1500 B, offered 150 Mbit/s)
  - Class 0 (Unshaped Flow 5, 64–1500 B, offered 350 Mbit/s)

| Traffic Class | Mode | Total Frames | Dropped | Sent | Wait After Eligible: Min / p50 / Mean / p99 / Max ($\mu$s) | Total Latency (Arr $\to$ TX Start): Mean / p99 / Max ($\mu$s) |
|---:|---|---:|---:|---:|---|---|
| **Class 3 (Highest)** | ATS Shaped | 362 | 94 | 268 | **0.01 / 1.15 / 2.29 / 10.10 / 11.14** | 240.39 / 306.51 / 308.06 (bounded by 300 $\mu$s MaxRes) |
| **Class 2** | ATS Shaped | 56 | 0 | 56 | **0.01 / 4.24 / 4.91 / 13.11 / 13.14** | 63.87 / 203.31 / 228.78 |
| **Class 1** | Unshaped SP | 121 | 0 | 121 | **0.05 / 2.15 / 5.04 / 31.59 / 34.09** | 5.04 / 31.59 / 34.09 (`elig == arr`) |
| **Class 0 (Lowest)** | Unshaped SP | 277 | 0 | 277 | **0.05 / 7.36 / 12.63 / 64.79 / 70.65** | 12.63 / 64.79 / 70.65 (`elig == arr`) |

- Note how Class 3's maximum wait after becoming eligible is **11.14 µs** — bounded by the serialization time of a single maximum-size 1500 B lower-priority frame on the 1 Gbit/s link ($12.0\,\mu\text{s}$), experimentally proving strict priority + non-preemption!

---

### 2.7 Experiment E7: Random Traffic & Flow Configurations vs. Golden Model (`sw/results/E7_summary.json`)
- **Figure:** `report_figures/E7_random_vs_golden.pdf`
- **Setup:** 4 random seeds × 1,000 frames = **4,000 frames** with random lengths (64–1500 B), random classes (0–3), random CIR/CBS/MaxRes/Group per flow, and ~15% unconfigured flows.

| Run Name | Seed | Configured Flows (of 16) | Total Frames | Held (Shaped) Frames | Dropped Frames | Golden Model Exact Match | Mismatches |
|---|---:|---:|---:|---:|---:|---:|---:|
| `E7_seed1` | 1 | 10 | 1,000 | 102 | 18 | **100.00% (1000 / 1000)** | **0** |
| `E7_seed2` | 2 | 13 | 1,000 | 185 | 12 | **100.00% (1000 / 1000)** | **0** |
| `E7_seed5` | 5 | 14 | 1,000 | 409 | 50 | **100.00% (1000 / 1000)** | **0** |
| `E7_seed13` | 13 | 13 | 1,000 | 319 | 165 | **100.00% (1000 / 1000)** | **0** |
| **Total** | — | — | **4,000** | **1,015** | **245** | **100.00% (4000 / 4000)** | **0** |

---

### 2.8 Experiment E8: Processing Latency & Core Throughput (`sw/results/E8_summary.json`)
- **Figure:** `report_figures/E8_latency_throughput.pdf`
- **Setup:** 200 back-to-back frames per run with `PACE_EN = 0` and `LINK = 0` (64-bit bus @ 100 MHz = 6.40 Gbit/s theoretical peak).

| Frame Length (B) | Class 0 Min Delay (ns) | Class 3 (ATS) Min Delay (ns) | Class 0 / 3 Median Burst Delay (ns) | Measured Ingress Rate (Gbit/s) | Measured Core Egress Throughput (Gbit/s) | Bus Efficiency (% of 6.4 Gbit/s) |
|---:|---:|---:|---:|---:|---:|---:|
| 64 | **50** (5 clks) | **100** (10 clks) | 1050 / 1100 | 5.689 | **5.128** | 80.1% |
| 128 | **50** (5 clks) | **100** (10 clks) | 1050 / 1100 | 6.024 | **5.694** | 89.0% |
| 256 | **50** (5 clks) | **100** (10 clks) | 1050 / 1100 | 6.206 | **6.026** | 94.2% |
| 512 | **50** (5 clks) | **100** (10 clks) | 1050 / 1100 | 6.302 | **6.207** | 97.0% |
| 1024 | **50** (5 clks) | **100** (10 clks) | 1050 / 1100 | 6.350 | **6.302** | 98.5% |
| 1500 | **50** (5 clks) | **100** (10 clks) | 1050 / 1100 | 6.349 | **6.316** | **98.7%** |

---

### 2.9 S2MM End-to-End Datapath Verification (`sw/run_s2mm.py`, `OUT_SINK = 0`)
- **T1 (Multi-Size Payload Loopback, `OUT_SINK=0, LINK=0`):**
  - Sent 6 frames (`64, 128, 256, 512, 1000, 1504 B`, i.e. `8, 16, 32, 64, 125, 188` beats) in a single MM2S DMA transfer.
  - Received 6 individual frames on `dma.recvchannel` (bounded by `m_axis_tlast`): **100% bit-exact payload match**, `RX=6, TX=6, DROP=0, events=6` → **PASS**.
- **T2 (Shaping + Drop + Strict Priority on S2MM, `OUT_SINK=0, PACE_EN=1`):**
  - Sent 6 frames (`[1, 2, 3, 4]` in Class 2 Flow 0 with `MaxRes=50 us`, `[6]` in Class 3 Flow 8, `[5]` in Class 2 Flow 0).
  - Frames 3 & 4 dropped by `MaxResidenceTime` and drained internally without asserting `m_axis_tvalid`.
  - Class 3 Frame 6 overtook held Class 2 Frame 2.
  - `dma.recvchannel` received the 4 surviving frames in exact order **`[1, 6, 2, 5]`** with 100% bit-exact payloads (`RX=6, TX=4, DROP=2, events=6`) → **PASS**.

---

## 3. Guide to All Generated Files (What to Keep & Where)

| Location | Files | What to Do With Them |
|---|---|---|
| **`d:\Vivado_projects\ATS_RP\sw\results\`** (and mirrored in **`d:\Vivado_projects\ATS_RP\results\`**) | `e1_hw.csv`, 37 `E2_*.csv`..`E8_*.csv` files, and `E2_summary.json`..`E8_summary.json` | **Keep as permanent raw hardware evidence.** Do not delete; `plot_results.py` reads these to regenerate plots at any time, and you can zip them if asked for raw experimental data during evaluation. |
| **`d:\Vivado_projects\ATS_RP\report_figures\`** (and **`sw\results\figures\`**) | `E1_hw_timeline.pdf/.png` through `E8_latency_throughput.pdf/.png` (8 PDF + 8 PNG figures) | **Ready for the report & presentation.** I already copied all 8 `.pdf` and `.png` plots directly into `report_figures/`, which is in `main.tex`'s `\graphicspath`. In LaTeX we will include the `.pdf` vector files; in PowerPoint (`ATS_Midsem_PPT.pptx`) use the `.png` files. |
| **`d:\Vivado_projects\ATS_RP\sw\`** | `ats_driver.py`, `ats_golden.py`, `ats_exp.py`, `run_e1.py`, `run_experiments.py`, `run_s2mm.py`, `plot_results.py`, `mock_ats.py`, `test_offline.py`, `README.md` | **Keep in the repository.** These are your Phase 2 PYNQ driver, golden model, hardware test suite, and plotting scripts. |
| **On the KR260 board (`/root/jupyter_notebooks/ats/`)** | `Untitled.ipynb` (your notebook), `ats.bit`, `ats.hwh` | **Copy back to the PC once (`scp`) for backup:**<br>1. Rename `Untitled.ipynb` in Jupyter to `ats_kr260_experiments.ipynb` and copy it into `d:\Vivado_projects\ATS_RP\sw\` so your executed notebook cells are saved in the repo.<br>2. Keep `ats.bit` and `ats.hwh` backed up (e.g., in `D:\Vivado_projects\ATS_KR260_BD\overlay_backup\`) before adding the System ILA tomorrow. |

