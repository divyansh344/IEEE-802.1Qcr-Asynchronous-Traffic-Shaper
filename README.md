> **Team project** — NIT Rourkela final-year project.
> **My role:** synthesizable Verilog RTL and FPGA prototyping on AMD Kria KR260 (AXI DMA loopback, PYNQ bit-exact verification).
> **Team:** Manjeet Marandi

# IEEE 802.1Qcr Asynchronous Traffic Shaper (ATS) — RTL Design & FPGA Prototype (AMD Kria KR260)

[![RTL & SW Verification CI](https://github.com/Manjeet-Marandi/Asynchronous_Traffic_Shaper/actions/workflows/ci.yml/badge.svg)](https://github.com/Manjeet-Marandi/Asynchronous_Traffic_Shaper/actions/workflows/ci.yml)
![Verilog-2001](https://img.shields.io/badge/RTL-Verilog--2001-blue)
![AMD Kria KR260](https://img.shields.io/badge/FPGA-AMD%20Kria%20KR260%20%28Zynq%20UltraScale%2B%29-red)
![Clock](https://img.shields.io/badge/Clock-100%20MHz%20%7C%20fmax%20%E2%89%88%20162.7%20MHz-brightgreen)
![Verification](https://img.shields.io/badge/Silicon%20Verification-0%20Golden%20Mismatches%20%2F%204%2C000%2B%20Frames-success)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)

A complete, synthesizable **IEEE 802.1Qcr Asynchronous Traffic Shaper (ATS)** egress port for Time-Sensitive Networking (TSN), written in **Verilog-2001** with **AXI4-Stream** datapath and **AXI4-Lite** control/telemetry interfaces, packaged as a Vivado IP core, and prototyped and silicon-verified on an **AMD Kria KR260** (`xck26-sfvc784-2LV-c`) FPGA.

---

## Executive Summary — Key Metrics at a Glance

| Category | Measured Result |
|---|---|
| **Standard & Scope** | IEEE 802.1Qcr ATS egress port — **16 flows**, **8 scheduler groups**, **4 strict-priority traffic classes**, 64-bit AXI4-Stream + 32-bit AXI4-Lite |
| **Core Footprint (`ats_top`)** | **3,418 LUTs (2.92%)**, **4,135 FFs (1.77%)**, **18 BRAM36 (12.50%)**, **3 DSP48E2 (0.24%)** on `xck26-sfvc784-2LV-c` |
| **Timing Closure @ 100 MHz** | **WNS = +3.855 ns**, **WHS = +0.012 ns**, **WPWS = +3.500 ns**, **0 / 48,644 failing endpoints** ($f_{\max} \approx \mathbf{162.7\text{ MHz}}$) |
| **Latency & Core Throughput** | **50 ns** (unshaped) / **100 ns** (ATS) pipeline delay; up to **6.32 Gbit/s** core egress throughput (**98.7%** of 64-bit @ 100 MHz bus) |
| **Silicon Verification** | **100.00% exact match** against behavioral simulation (22/22 benchmark frames) and bit-exact Python golden model across **4,000 random frames** + bit-exact AXI DMA **S2MM payload loopback** |
| **Power & Thermals** | **2.789 W** total on-chip power (dominated by Zynq UltraScale+ PS8), **31.5 °C** junction temperature (**53.5 °C** thermal margin) |

---

## Architecture & Microarchitecture Highlights

ATS enforces per-flow token-bucket arrival curves ($\text{bytes}(\Delta t) \le \text{CBS} + \text{CIR} \cdot \Delta t$) using only a switch's **local clock**—eliminating the network-wide clock synchronization required by IEEE 802.1Qbv TAS—while preserving FIFO consistency across shared scheduler groups (interleaved regulators) and dropping frames whose holding time would exceed `MaxResidenceTime`.

### Core Microarchitecture (`ats_top`)

![ATS Core Architecture](docs/figures/ats_architecture.png)

### System Integration on AMD Kria KR260 (`ats_kr260`)

![KR260 Vivado Block Design](docs/figures/kr260_block_design.png)

### RTL Module Hierarchy (`rtl/`)

| Module | File | Responsibility |
|---|---|---|
| `ats_axi` | [`rtl/ats_axi.v`](rtl/ats_axi.v) | Packaged Vivado IP top: AXI4-Lite slave registers, one-clock command pulses, 16-cycle core soft reset, 1024×403-bit BRAM event FIFO, and `OUT_SINK` mux |
| `ats_top` | [`rtl/ats_top.v`](rtl/ats_top.v) | Synthesizable ATS egress port tying together ingress, scheduler, 4× data FIFOs, 4× descriptor FIFOs, tx selection, and counters |
| `ats_timer` | [`rtl/ats_timer.v`](rtl/ats_timer.v) | Free-running 64-bit local nanosecond clock (`+10 ns` per 100 MHz cycle; >584 years without wrap) |
| `ats_ingress` | [`rtl/ats_ingress.v`](rtl/ats_ingress.v) | Store-and-forward 64-bit AXI4-Stream ingress, inline 64-bit test-header parser (`HDR_MODE=1`) or `tuser`/`tlast` mode (`HDR_MODE=0`), arrival timestamper, and 32-bit release-time pacer |
| `ats_scheduler` | [`rtl/ats_scheduler.v`](rtl/ats_scheduler.v) | 6-state pipelined IEEE 802.1Qcr FSM, Q16.16 DSP rate multiplier, LUTRAM per-flow config tables, and per-group eligibility state |
| `ats_sync_fifo` | [`rtl/ats_sync_fifo.v`](rtl/ats_sync_fifo.v) | Parameterized First-Word-Fall-Through (FWFT) FIFO with registered read output and explicit `RAM_STYLE` (`"block"` / `"distributed"`) inference |
| `ats_tx_select` | [`rtl/ats_tx_select.v`](rtl/ats_tx_select.v) | Per-class eligibility gate (`now_ns >= head.elig`), non-preemptive strict-priority arbiter, dropped-frame drainer, programmable egress link-rate model, and per-frame event generator |

### Key Hardware Design Decisions

1. **Division-Free Q16.16 DSP Rate Arithmetic:** Instead of runtime hardware division (`L / CIR`), software precomputes the reciprocal rate in unsigned Q16.16 fixed-point with safe ceiling rounding: $q = \lceil (8000 / \text{CIR}_{\text{Mbps}}) \cdot 2^{16} \rceil$, and `EmptyToFullDuration = (CBS * q) >> 16`. In `ats_scheduler.v`, `LengthRecoveryDuration = (r_len * r_rate) >> 16` maps cleanly to **2 DSP48E2 slices** inside a **6-cycle pipelined FSM** (16.7 Mpps @ 100 MHz, scaling to 27.1 Mpps @ 162.7 MHz—over $18\times$ the 1 Gbit/s minimum-frame line rate). Unshaped flows/classes bypass in 1 cycle.
2. **Hybrid BRAM + LUTRAM Memory Partitioning:** The 4 per-class payload FIFOs ($2048 \times 73\text{ bit} = 16\text{ KB}$ each) infer **18 BRAM36 tiles** (4.5 per class), while the 4 compact descriptor FIFOs ($64 \times 129\text{ bit}$) and 16-flow configuration tables infer **688 LUTRAMs**, saving ~2,700 flip-flops. The hardware telemetry event FIFO ($1024 \times 403\text{ bit}$) uses **11.5 BRAM36 tiles** and only 236 LUTs.
3. **Cycle-Accurate On-Chip Instrumentation:** To isolate silicon verification from Linux/PYNQ OS scheduling jitter, `ats_ingress.v` embeds a 32-bit nanosecond **release-time pacer** (allowing a single AXI DMA MM2S transfer to inject frames at deterministic 10 ns timestamps), while `ats_axi.v` captures a **403-bit per-frame hardware telemetry record** (`arrival`, `eligibility`, `tx_start`, `tx_end`, `drop`, `class`, `length`, `hdr0/hdr1`) for every processed frame.

### AXI4-Lite Register Map (`rtl/ats_axi.v`)

| Offset | Register | Access | Description / Reset Value |
|---|---|---|---|
| `0x00` | `ID` | RO | IP identifier: `0x41545302` (`"ATS\x02"`) |
| `0x04` | `CTRL` | RW | `[3:0]` `ATS_EN` (`0xC`), `[8]` `PACE_EN` (`0`), `[9]` `OUT_SINK` (`1`), `[16]` `EV_EN` (`1`); reset `0x0001020C` |
| `0x08` | `LINK` | RW | `[7:0]` Egress link serialization rate in ns/byte (reset `8` = 1 Gbit/s; `0` = link model off) |
| `0x0C` | `CMD` | WO | One-clock pulses: `[0]` `CFG_COMMIT`, `[1]` `PACE_START`, `[2]` `EV_CLEAR`, `[31]` `SOFT_RESET` (16-clock core reset) |
| `0x10`–`0x18` | `CFG_FLOW`, `CFG_GROUP`, `CFG_NS_PER_BYTE` | RW | Target flow `[3:0]`, scheduler group `[2:0]`, and Q16.16 ns/byte rate (`0` = unshaped) |
| `0x20`–`0x2C` | `CFG_E2F_LO/HI`, `CFG_MAXRES_LO/HI` | RW | 64-bit `EmptyToFullDuration` (ns) and `MaxResidenceTime` (ns) |
| `0x40`–`0x4C` | `NOW_LO/HI`, `PACE_T0_LO/HI` | RO | 64-bit local clock (`NOW_LO` latches `NOW_HI`) and pacer epoch `pace_t0` |
| `0x50`–`0x58` | `RX_COUNT`, `TX_COUNT`, `DROP_COUNT` | RO | 32-bit received, transmitted, and `MaxResidenceTime`-dropped frame counters |
| `0x5C` | `STATUS` | RO | `[0]` `link_busy`, `[1]` `ev_empty`, `[2]` `ev_full`, `[3]` `s_axis_tvalid`, `[4]` `s_axis_tready` |
| `0x60`–`0x64` | `EV_LEVEL`, `EV_LOST` | RO | Current event FIFO occupancy and dropped-event counter |
| `0x80` | `EV_INFO` | RO | Head event metadata: `[0]` valid, `[1]` drop, `[3:2]` class, `[31:16]` frame length (bytes) |
| `0x84`–`0xB0` | `EV_HDR0/1`, `EV_ARRIVAL`, `EV_ELIG`, `EV_TXSTART`, `EV_TXEND` | RO | 64-bit LO/HI timestamp and header fields of the head event |
| `0xC0` | `EV_POP` | WO | Any write pops the head entry from the event FIFO |

---

## FPGA Implementation Results (AMD Kria KR260, Vivado 2022.1)

Target device: **Zynq UltraScale+ `xck26-sfvc784-2LV-c`**, single PL clock domain `pl_clk0 = 100.0 MHz`.

### Post-Implementation Hierarchical Resource Utilization

| Hierarchy Instance | Module / Role | CLB LUTs (117,120) | LUTRAM (57,600) | FFs (234,240) | BRAM36 (144) | DSP48E2 (1,248) |
|---|---|---:|---:|---:|---:|---:|
| **`ats_kr260_wrapper`** | **Full System Overlay** | **8,971 (7.66%)** | **1,530 (2.66%)** | **12,316 (5.26%)** | **32.5 (22.57%)** | **3 (0.24%)** |
| └─ **`ats_axi_0`** | **ATS 802.1Qcr Custom IP** | **3,754 (3.21%)** | **688 (1.19%)** | **4,465 (1.91%)** | **29.5 (20.49%)** | **3 (0.24%)** |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_core` | `ats_top` (ATS core + 4×16 KB FIFOs) | 3,418 (2.92%) | 688 (1.19%) | 4,135 (1.77%) | 18.0 (12.50%) | 3 (0.24%) |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_ev_fifo` | `ats_sync_fifo` (1024×403b event FIFO) | 236 (0.20%) | 0 (0.00%) | 23 (0.01%) | 11.5 (7.99%) | 0 (0.00%) |
| &nbsp;&nbsp;&nbsp;&nbsp;└─ *(AXI-Lite glue)* | Register file & read mux | 100 (0.09%) | 0 (0.00%) | 307 (0.13%) | 0.0 (0.00%) | 0 (0.00%) |
| └─ `axi_dma_0` | AXI DMA (64-bit MM2S / S2MM) | 1,695 (1.45%) | 128 (0.22%) | 2,471 (1.05%) | 3.0 (2.08%) | 0 (0.00%) |
| └─ `axi_smc` | AXI SmartConnect (`S_AXI_HP0_FPD`) | 2,182 (1.86%) | 624 (1.08%) | 3,881 (1.66%) | 0.0 (0.00%) | 0 (0.00%) |
| └─ `ps8_0_axi_periph` | AXI Interconnect (`M_AXI_HPM0_FPD`) | 1,328 (1.13%) | 89 (0.15%) | 1,466 (0.63%) | 0.0 (0.00%) | 0 (0.00%) |
| └─ `rst_ps8_0_99M` | Processor System Reset | 15 (0.01%) | 1 (0.00%) | 33 (0.01%) | 0.0 (0.00%) | 0 (0.00%) |

### Timing Closure & On-Chip Power Summary

| Metric | Value | Notes |
|---|---|---|
| **Setup Slack (WNS / TNS)** | **+3.855 ns / 0.000 ns** | 0 / 48,644 failing endpoints; $T_{\text{crit}} = 6.145\text{ ns} \implies f_{\max} \approx \mathbf{162.7\text{ MHz}}$ |
| **Hold Slack (WHS / THS)** | **+0.012 ns / 0.000 ns** | 0 / 48,644 failing endpoints |
| **Pulse Width Slack (WPWS / TPWS)** | **+3.500 ns / 0.000 ns** | 0 / 14,732 failing endpoints |
| **Total On-Chip Power** | **2.789 W** | Dominated by Zynq UltraScale+ Processing System (`PS8`) |
| **Junction Temperature ($T_J$)** | **31.5 °C** | Ambient 25.0 °C, thermal margin **53.5 °C (22.8 W)**, $\theta_{\text{JA}} = 2.3\text{ °C/W}$ |

---

## Hardware-on-Silicon Verification Results (`E1`–`E8` + `S2MM`)

All 9 experiments (47 logged hardware runs across `E1`–`E8` plus end-to-end `S2MM` verification) were executed on the AMD Kria KR260 board via PYNQ and automatically audited against the bit-exact Python golden model (`sw/ats_golden.py`) for eligibility accuracy, drop decisions, FIFO ordering, strict priority, link serialization, and `EV_LOST == 0`.

| Exp. | Hardware Test Scenario | Key Silicon Measurement | Result |
|---|---|---|---|
| **E1** | 22-frame 802.1Qcr benchmark vs. simulation | **0 ns** eligibility error (20/20 TX), **2/2** exact drops, **0 ns** vs. Phase 2 xsim (`RX=22, TX=20, DROP=2`) | **PASS** |
| **E2** | Token-bucket shaping curve (50×1000 B, CIR 100 Mbit/s, CBS 1500/3000 B) | Immediate burst = **1 / 3 frames**; exact **80,000 ns** steady-state gap; **0.0 B** envelope excess | **PASS** |
| **E3** | 12-point CIR/CBS sweep (50–500 Mbit/s × 1500–6000 B, 60 frames/run) | **0.000%** rate error across all 12 points; burst = $\lfloor \text{CBS}/1000 \rfloor \cdot 1000\text{ B}$ | **PASS** |
| **E4** | `MaxResidenceTime` sweep (20–500 µs, 800 Poisson frames @ 90 & 150 Mbit/s) | Drop ratio scales **11.88% → 0.63%** (90 Mbit/s) & **31.75% → 28.13%** (150 Mbit/s); max held strictly $\le \text{MaxRes}$ | **PASS** |
| **E5** | Scheduler group ordering (4 flows, 2 classes: same / mixed / separate groups) | Eligibility overtakes: **0** (shared group) vs. **1** (mixed) vs. **8** (separate groups) | **PASS** |
| **E6** | 4-class high-load contention (816 frames, 749 Mbit/s aggregate on 1G link) | Class 3 max post-eligibility wait = **11.14 µs** (< 12.0 µs single 1500 B non-preemptive frame) vs. Class 0 max **70.65 µs** | **PASS** |
| **E7** | Randomized traffic & flow-config stress test (4 seeds × 1,000 frames) | **4,000 / 4,000 frames (100.00%)** bit-exact match (1,015 shaped, 245 dropped, **0 mismatches**) | **PASS** |
| **E8** | Pipeline latency & throughput sweep (64–1500 B, `LINK=0`, `PACE_EN=0`) | Min pipeline delay: **50 ns** (Class 0) / **100 ns** (Class 3 ATS); peak core egress **6.316 Gbit/s** (98.7% bus eff.) | **PASS** |
| **S2MM** | End-to-end AXI DMA MM2S → ATS → S2MM loopback (`OUT_SINK=0`) | **100% bit-exact payloads** (64–1504 B); dropped frames drained internally; priority reordering `[1, 6, 2, 5]` verified | **PASS** |

> **Simulation vs. Silicon (`E1`):** Across all 22 benchmark frames, KR260 hardware produces **0 ns** eligibility difference on all 20 transmitted frames and **2/2** identical `MaxResidenceTime` drops compared to the Phase 1 behavioral reference model, with a deterministic **10–117 ns** fixed pipeline offset (mean **0.686%** latency delta) arising from the 100 MHz clock domain and 6-stage DSP scheduler—and **0 ns** delta against Phase 2 Vivado xsim.

### Selected KR260 Silicon Measurement Plots

| Token-Bucket Shaping Envelope (`E2`) | `MaxResidenceTime` Bound Compliance (`E4`) |
| :---: | :---: |
| ![E2 Shaping Curve](docs/figures/E2_shaping_curve.png) | ![E4 MaxResidenceTime](docs/figures/E4_maxres.png) |
| **4-Class Contention & Strict Priority (`E6`)** | **Pipeline Delay & 6.32 Gbit/s Throughput (`E8`)** |
| ![E6 Latency Per Class](docs/figures/E6_latency_per_class.png) | ![E8 Latency and Throughput](docs/figures/E8_latency_throughput.png) |

For full per-frame tables, resource breakdowns, and experimental methodology, see [`docs/PHASE2_RESULTS_AND_STATS.md`](docs/PHASE2_RESULTS_AND_STATS.md) and the full technical report [`docs/PROJECT_REPORT.pdf`](docs/PROJECT_REPORT.pdf).

---

## Quick Start — Reproducing Simulations & Offline Tests

Every RTL testbench and the Python golden-model verification suite can be run locally without an FPGA board using **Icarus Verilog** (`iverilog`/`vvp`) and **Python 3** (`numpy`, plus `matplotlib` for plot regeneration).

### One-Command Verification via `Makefile`

```bash
# Run all RTL simulations (core + AXI wrapper + behavioral model) and Python offline self-test
make all

# Individual targets
make sim_core    # Synthesizable ATS core (22-frame 802.1Qcr suite + 60-frame random stress test)
make sim_axi     # Full AXI4-Lite + AXI4-Stream IP wrapper testbench (T1–T5)
make sim_behav   # Phase 1 behavioral reference model (22 hand-calculated checks)
make test_sw     # Python golden-model + fault-injection negative tests (no FPGA required)
make plots       # Regenerate all 8 experiment figures in docs/figures/ from results/
make clean       # Remove compiled simulation binaries and temporary artifacts
```

### Direct Command-Line Reproduction

**Icarus Verilog (`iverilog` + `vvp`):**
```bash
# 1. Synthesizable ATS core RTL simulation
iverilog -g2005 -o build_core.vvp rtl/ats_timer.v rtl/ats_ingress.v rtl/ats_scheduler.v rtl/ats_sync_fifo.v rtl/ats_tx_select.v rtl/ats_top.v sim/tb_ats_top.v && vvp build_core.vvp

# 2. Full AXI4-Lite + AXI4-Stream IP wrapper simulation (T1-T5)
iverilog -g2005 -o build_axi.vvp rtl/ats_timer.v rtl/ats_ingress.v rtl/ats_scheduler.v rtl/ats_sync_fifo.v rtl/ats_tx_select.v rtl/ats_top.v rtl/ats_axi.v sim/tb_ats_axi.v && vvp build_axi.vvp

# 3. Phase 1 behavioral reference model simulation
iverilog -g2005 -o build_behav.vvp behavioral_model/rtl/*.v behavioral_model/sim/tb_ats_top.v && vvp build_behav.vvp
```

**Vivado `xsim`:**
```bash
# Core testbench
xvlog rtl/ats_timer.v rtl/ats_ingress.v rtl/ats_scheduler.v rtl/ats_sync_fifo.v rtl/ats_tx_select.v rtl/ats_top.v sim/tb_ats_top.v && xelab tb_ats_top -s sim_core && xsim sim_core -R

# AXI IP wrapper testbench
xvlog rtl/ats_timer.v rtl/ats_ingress.v rtl/ats_scheduler.v rtl/ats_sync_fifo.v rtl/ats_tx_select.v rtl/ats_top.v rtl/ats_axi.v sim/tb_ats_axi.v && xelab tb_ats_axi -s sim_axi && xsim sim_axi -R
```

**Python Offline Golden-Model Self-Test & Plot Regeneration:**
```bash
python3 sw/test_offline.py /tmp/ats_mock_out
python3 sw/plot_results.py results docs/figures
```

To package the IP, build the KR260 bitstream in Vivado 2022.1, and run the experiments on hardware via PYNQ, follow [`docs/FPGA_BUILD_GUIDE.md`](docs/FPGA_BUILD_GUIDE.md) and [`sw/README.md`](sw/README.md).

---

## Repository Structure

```text
.
├── .github/workflows/ci.yml           # GitHub Actions CI (Icarus Verilog sims + Python golden-model tests)
├── Makefile                           # One-command simulation, verification, and plotting targets
├── LICENSE                            # MIT License
├── rtl/                               # Synthesizable Verilog-2001 RTL (target: AMD Kria KR260 @ 100 MHz)
│   ├── ats_axi.v                      # AXI4-Lite/AXI4-Stream IP top + 1024x403b BRAM Event FIFO
│   ├── ats_top.v                      # Core ATS egress port (4 classes, 16 flows, 8 scheduler groups)
│   ├── ats_timer.v                    # 64-bit local nanosecond timer (+10 ns / cycle)
│   ├── ats_ingress.v                  # Store-and-forward ingress, header parser & release-time pacer
│   ├── ats_scheduler.v                # 6-state FSM, Q16.16 DSP rate engine, LUTRAM flow tables
│   ├── ats_sync_fifo.v                # Parameterized FWFT FIFO (BRAM / distributed LUTRAM)
│   └── ats_tx_select.v                # Eligibility gate, strict-priority arbiter, link model & telemetry
├── sim/                               # Self-checking RTL testbenches (Vivado xsim & Icarus Verilog)
│   ├── tb_ats_top.v                   # Core testbench (22-frame 802.1Qcr suite + 60-frame random stress)
│   └── tb_ats_axi.v                   # Wrapper testbench (AXI4-Lite regs, commands, Event FIFO, AXIS T1-T5)
├── behavioral_model/                  # Phase 1 reference behavioral Verilog model (1 GHz / 1 ns)
│   ├── rtl/                           # 6 behavioral reference modules
│   └── sim/tb_ats_top.v               # 22-frame hand-calculated reference testbench
├── constraints/
│   └── clk_freq.xdc                   # 100 MHz clock constraint for OOC synthesis of ats_top
├── sw/                                # PYNQ driver, bit-exact golden model, KR260 test suite & plots
│   ├── ats_driver.py                  # AXI4-Lite register driver, Q16.16 config & AXI DMA burst runner
│   ├── ats_golden.py                  # Bit-exact Python 802.1Qcr golden model & invariant verifier
│   ├── ats_exp.py                     # Automated hardware experiment suite (E2–E8)
│   ├── run_e1.py                      # E1: 22-frame hardware-vs-simulation comparison script
│   ├── run_experiments.py             # CLI / Jupyter runner for E2–E8
│   ├── run_s2mm.py                    # End-to-end AXI DMA MM2S -> ATS -> S2MM loopback & drop verifier
│   ├── plot_results.py                # Regenerates all 8 publication figures from results/
│   ├── mock_ats.py                    # Cycle-accurate software stand-in for offline CI testing
│   ├── test_offline.py                # Offline self-test + fault-injection negative tests
│   └── README.md                      # Board execution & software guide
├── results/                           # Verified KR260 hardware logs (47 CSV runs + 7 JSON summaries, 0 mismatches)
└── docs/
    ├── figures/                       # Architecture diagrams, Vivado BD & KR260 measurement plots
    ├── PHASE2_RESULTS_AND_STATS.md    # Complete post-impl timing, power, utilization & E1–E8 tables
    ├── FPGA_BUILD_GUIDE.md            # Vivado IP packaging, BD integration & PYNQ deployment guide
    └── PROJECT_REPORT.pdf             # Full technical project report
```

---

## License & Acknowledgments

This project is released under the [MIT License](LICENSE).

Developed by **Divyansh Tripathi** and **Manjeet Marandi** under the guidance of **Prof. Suman Kumar Dey**, Department of Electrical Engineering, **National Institute of Technology (NIT) Rourkela**.
