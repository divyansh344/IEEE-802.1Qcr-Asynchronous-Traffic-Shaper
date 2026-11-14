# Phase 2 Plan: IEEE 802.1Qcr ATS on the AMD Kria KR260

This is the working guide for Phase 2. It is written for two readers:

- **the student** following it step by step in Vivado and on the board, and
- **an AI agent** helping with any step. Every step lists its inputs, what to do,
  and a **Done when** check, so work can stop and restart at any step.

`README.md` describes Phase 1, the simulation model that is finished.
This file covers everything from the reviewed RTL up to measurements on the KR260.

---

## 0. Summary of the decisions

| Topic | Decision | Why |
|---|---|---|
| Software path on the board | **Kria-PYNQ (PYNQ 3.0 on Ubuntu 22.04)**, used from **VS Code Remote-SSH** and Jupyter in the browser | PYNQ loads the bitstream, drives the AXI DMA and reads registers in a few lines of Python, without device trees, UIO or a DMA driver. Pure Linux (`xmutil`, `.dtbo`, `/dev/mem`, `udmabuf`) is kept only as a fallback (section 11). |
| Data path on the board | **PS DDR → AXI DMA (MM2S) → ATS core → (sink or AXI DMA S2MM)** | Traffic does not have to cross a real Ethernet PHY. Arrival times are set exactly by the release-time pacer, and every frame's timestamps are recorded in hardware. This shows the ATS working in real time on the FPGA. |
| Control path | **AXI4-Lite** register wrapper `ats_axi.v` around `ats_top` | Configuration, statistics, and the per-frame event (timestamp) FIFO |
| Clock | **pl_clk0 = 100 MHz**, `CLK_PERIOD_NS = 10` | A 64-bit datapath at 100 MHz carries 6.4 Gbit/s, far above the modelled 1 Gbit/s port, and timing closes easily |
| Egress port | **1 Gbit/s link model** in hardware (`cfg_link_ns_per_byte = 8`) | Reproduces the Phase 1 link behaviour: busy link, strict priority, no pre-emption |
| Vivado | **2022.1** (same as Phase 1) in a **new** project `ATS_KR260` | Matches PYNQ 3.0. Keeps the Phase 1 project (ZedBoard part) unchanged for the report. |
| Ethernet cables | **One cable (the one in the kit) in J10C** (board ↔ router or PC) | J10C = "Ethernet 1 (PS)", the primary Linux interface (UG1092). Needed only for SSH/Jupyter. More cables are needed only for the optional real-Ethernet stage (section 12). |

---

## 1. Hardware and software checklist

### 1.1 Hardware

| Item | Needed? | Notes |
|---|---|---|
| KR260 Starter Kit (K26 SOM + carrier + fan) | yes | |
| 12 V power adapter (in the kit) | yes | |
| microSD card with Ubuntu 22.04 + Kria-PYNQ | yes | Already set up |
| **Ethernet cable #1** (in the kit) | **yes** | Board port **J10C** to your router (best: the board gets internet and an IP from DHCP), or directly to the laptop. See below. |
| USB-A to micro-USB cable (in the kit), port **J4** | strongly recommended | UART console (find the IP, recover a hung board) and JTAG (Vivado Hardware Manager/ILA) over the same cable |
| Ethernet cable #2 | **not needed** for the main plan | Only for the optional real-Ethernet stage (section 12) |
| USB-Ethernet adapter for the laptop | only if the laptop has no RJ45 port **and** you connect the board directly to it | With a router, the laptop can be on Wi-Fi |

**Which RJ45 port? Use J10C.** The four RJ45 jacks form a 2 × 2 stack (UG1092, Figure 2 and Table 2):

| Jack | Name | Connected to | Use in this project |
|---|---|---|---|
| **J10C** (bottom, right stack) | **Ethernet 1 (PS)**, RGMII | PS GEM | **SSH/Jupyter cable. UG1092: "the primary Ethernet interface in Linux" and the port used by the boot image recovery tool** |
| J10D (top, right stack) | Ethernet 0 (PS), SGMII | PS GEM | not used |
| J10B (top, left stack) | Ethernet 2 (PL), RGMII on HPA | PL | only for the optional stage 12 |
| J10A (bottom, left stack) | Ethernet 3 (PL), RGMII on HPB | PL | only for the optional stage 12 |

The PL ports (J10A/J10B) do nothing unless the PL design contains an Ethernet MAC, and the ATS design has none.
If `ip a` on the UART console shows no IPv4 address on J10C's interface, check the cable/router first.

**Direct laptop connection** (no router): give the laptop a static IP such as `192.168.1.10/24` on that adapter and the board
`sudo ip addr add 192.168.1.20/24 dev <eth>` (or make it permanent with netplan). The board then
has no internet access, which is fine for running experiments. With a router you can
also `apt install` and `pip install` on the board.

### 1.2 Software on the PC

- Vivado 2022.1, plus the **KR260 board files**: Vivado → *Tools → Vivado Store → Boards* →
  install *Kria KR260 Robotics Starter Kit* (and the K26 SOM if it is listed separately).
- VS Code with the **Remote - SSH** extension.
- PuTTY (already installed) for the UART console: 115200 baud, 8N1. The micro-USB cable shows up
  as several COM ports; the Linux console is usually the **second** of the group (check Device Manager).
- Icarus Verilog (already installed) and/or Vivado xsim for simulation.

### 1.3 Check the board setup (5 minutes, do this first tomorrow)

```bash
# on the PC
ssh ubuntu@<board-ip>

# on the board
cat /etc/lsb-release                 # Ubuntu 22.04
sudo xmutil listapps                 # which PL app is loaded at boot (see note below)
ls /etc/profile.d/pynq_venv.sh       # Kria-PYNQ installed
sudo bash -c 'source /etc/profile.d/pynq_venv.sh && python3 -c "import pynq; print(pynq.__version__)"'
```
Jupyter: `http://<board-ip>:9090/lab` (default password `xilinx`).

**Done when:** you can SSH in from VS Code, Jupyter opens, and PYNQ prints a version (3.0.x).
Write the PYNQ version in your notes. PYNQ 3.0.x works with Vivado 2022.1 bitstreams.

> Note: according to UG1092, the `kr260-dp` app is **loaded at boot by default** (active = 1 in
> `xmutil listapps`). Run `sudo xmutil unloadapp` once after each boot, before loading the ATS overlay.

---

## 2. The reviewed Phase 2 RTL

Location: `phase2_fpga_rtl_backup/` (copy these files into the new project tomorrow, section 4).
All files are plain Verilog-2001 with a `timescale` (xsim needs one in every file).

| File | Role |
|---|---|
| `ats_top.v` | Core top: ingress → scheduler → per-class queues → transmission selection; cfg/status/event ports (no AXI-Lite yet) |
| `ats_timer.v` | Local time `now_ns` (+10 ns per clock) |
| `ats_ingress.v` | AXI-Stream in, header parsing, length-based framing, ArrivalTime stamp, **release-time pacer** |
| `ats_scheduler.v` | 802.1Qcr eligibility time (token bucket emulation), 6-clock FSM, Q16.16 rate |
| `ats_sync_fifo.v` | FWFT FIFO with a registered RAM read (**maps to BRAM or LUTRAM**) |
| `ats_tx_select.v` | Eligibility gate, strict priority, **1 Gbit/s link model**, **per-frame event record** |
| `tb_ats_top.v` | Self-checking testbench (simulation only) |
| `clk_freq.xdc` | 100 MHz clock, only for an out-of-context synthesis of `ats_top` |

### 2.1 Review findings and fixes (done on 2026-11-10)

| # | Problem in the old Phase 2 RTL | Effect | Fix |
|---|---|---|---|
| 1 | Class/flow came from `s_axis_tuser` | The **AXI DMA has no TUSER** in simple mode, so every frame would have been class 0 / flow 0 | `HDR_MODE = 1`: class/flow/length come from a 64-bit **test header** in the first beat (format in 2.2). `HDR_MODE = 0` keeps the tuser mode for a future MAC. |
| 2 | Frame end = `tlast` | **MM2S in simple mode asserts tlast only at the end of a whole transfer**, so N frames sent in one transfer would become one giant frame | Header mode ends a frame after `length` bytes and clears the `tkeep` bits of the padding. Many frames can now be sent in one DMA transfer. |
| 3 | `BucketEmptyTime = 0` on configuration | The bucket started empty (Phase 1 had already fixed this) | On `cfg_we`: `BucketEmptyTime = now - EmptyToFullDuration` (saturated at 0), so the bucket starts **full** |
| 4 | An unconfigured flow in an ATS class was shaped with rate 0 **and used group 0** | It changed group 0's GroupEligibilityTime and could be held by it | Per-flow `flow_on` bit: a flow with `ns_per_byte = 0` or never configured is not shaped, never dropped, and changes no state (same rule as Phase 1) |
| 5 | `cfg_we` in the same clock as a frame commit of the same flow | The commit silently overwrote the new configuration | The configuration write now comes last and wins |
| 6 | FIFO with an asynchronous read (`dout = mem[rd_ptr]`) | The 4 data FIFOs **could never map to BRAM** and would take thousands of LUTs | FWFT FIFO with a registered read plus an output register; `RAM_STYLE` "block" (data) / "distributed" (descriptors). Full throughput is kept. |
| 7 | `RATE_W = 48` (Q32.16) | A wider multiplier than needed | **Q16.16** (CIR from 122 kbit/s to more than 10 Gbit/s); 16 × 32 multiplier = 2 DSPs |
| 8 | Per-flow config arrays reset in a loop | About 2.7k flip-flops | Config arrays in LUT RAM, no reset needed thanks to `flow_on` |
| 9 | No egress link model | Output ran at DMA speed (6.4 Gbit/s), so the busy-link/strict-priority behaviour (Phase 1 Test 4) could not be seen | `cfg_link_ns_per_byte`: the next frame cannot start before `start + (len + LINK_OVH_BYTES) * ns_per_byte` |
| 10 | No way to see times on the board | Software cannot timestamp frames accurately | **Event record** per frame (`ev_*`): header words, length, drop, arrival, eligibility, tx start, tx end |
| 11 | No way to make exact arrival times from a DMA | Experiments would not be repeatable | **Release-time pacer**: a frame enters only when `ns since PACE_START >= header.release` |
| 12 | Clock mismatch (RTL 8 ns, xdc 10 ns), no `timescale` | Wrong time base; xsim elaboration error | 100 MHz / 10 ns everywhere; `timescale` in every file |

Other behaviour, unchanged from before and still correct:
- Strict priority between classes and a FIFO within each class (head-of-line blocking within a class, as in Phase 1).
- Ingress uses **backpressure** (tready = 0) when a class queue is full. This is fine with a DMA source.
  A real MAC cannot be paused, so it would need drop-on-full (section 12).
- Configure flows only while they carry no traffic.

### 2.2 Test header (HDR_MODE = 1), little-endian 64-bit word = first 8 bytes of the frame

| Bits | Field |
|---|---|
| `[15:0]` | frame length in bytes, including this header (at least 16; real Ethernet frames are 64..1518) |
| `[23:16]` | flow id (low 4 bits used) |
| `[31:24]` | traffic class (low 2 bits used) |
| `[63:32]` | release time in ns after `PACE_START` (used only when the pacer is on; max about 4.29 s) |

Beat 1 (bytes 8-15) is free payload. The testbench and the software put the **sequence number** there:
`{16'hA5A5, seq[15:0], 32'd1}`. Each frame starts on an 8-byte boundary in the DMA buffer.
Software pads the frame to a multiple of 8 bytes; the padding bytes are not counted.

**Exact arrival time:** a frame of `B = ceil(len/8)` beats released at `R` arrives (last beat)
at `pace_t0 + R + (B-1)*10 ns`, so to make it arrive at `A`, use `R = A - (B-1)*10`.

### 2.3 Simulation results (Icarus 12 and Vivado 2022.1 xsim, same output)

```
 id flow cls  len |  arrival   eligible     held | tx start    tx end   latency | check
  1   0   3  1000 |   100.000    100.000    0.000 |   100.100   108.100     8.100 | PASS
  2   0   3  1000 |   108.000    140.000   32.000 |   140.060   148.060    40.060 | PASS
  3   0   3  1000 |   116.000    220.000  104.000 |   220.010   228.010   112.010 | PASS
  4   0   3  1000 |   124.000    300.000  176.000 |   300.010   308.010   184.010 | PASS
  5   1   0  1000 |   132.000    132.000    0.000 |   132.050   140.050     8.050 | PASS
  6   4   2  1000 |   400.000    400.000    0.000 |   400.100   408.100     8.100 | PASS
  7   4   2  1000 |   408.000    440.000   32.000 |   440.010   448.010    40.010 | PASS
  8   5   2  1000 |   416.000    440.000   24.000 |   448.020   456.020    40.020 | PASS
  9   7   3  1000 |   600.000    600.000    0.000 |   600.100   608.100     8.100 | PASS
 10   7   3  1000 |   608.000    640.000   32.000 |   640.010   648.010    40.010 | PASS
 11   7   3  1000 |   616.000  (  720.000)        - |        -- dropped --          | PASS
 12   7   3  1000 |   624.000  (  720.000)        - |        -- dropped --          | PASS
 13   7   3  1000 |   700.000    720.000   20.000 |   720.010   728.010    28.010 | PASS
 14   9   0  1500 |   800.000    800.000    0.000 |   800.050   812.050    12.050 | PASS
 15   9   0  1500 |   802.000    802.000    0.000 |   832.080   844.080    42.080 | PASS
 16  10   1  1000 |   804.000    804.000    0.000 |   824.070   832.070    28.070 | PASS
 17   8   3  1500 |   806.000    806.000    0.000 |   812.060   824.060    18.060 | PASS
 18   0   3   500 |  1000.000   1000.000    0.000 |  1000.100  1004.100     4.100 | PASS
 19   0   3   500 |  1004.000   1004.000    0.000 |  1004.110  1008.110     4.110 | PASS
 20   0   3   500 |  1008.000   1008.000    0.000 |  1008.120  1012.120     4.120 | PASS
 21   0   3   500 |  1012.000   1040.000   28.000 |  1040.010  1044.010    32.010 | PASS
 22   0   3   500 |  1016.000   1080.000   64.000 |  1080.010  1084.010    68.010 | PASS
 PART B: 60 random frames, burst, random backpressure: received 82, sent 78, dropped 4
 ALL CHECKS PASSED
```
- **Every eligibility time and drop decision is identical to the Phase 1 hand calculation.**
- tx start is 10 to 100 ns later than in Phase 1 because the real pipeline takes 10 clocks
  (ingress 1, scheduler 6, FIFO 2, selection 1) instead of 3 ns. This is the hardware's processing delay.
- The testbench was also run against a deliberately broken scheduler (GroupEligibilityTime
  not updated). It reported the error at frame 8, so the checks really test something.

Run it: `iverilog -g2005 -o ats.vvp phase2_fpga_rtl_backup/*.v && vvp ats.vvp`
(or in Vivado: add the 6 design files + `tb_ats_top.v` as a simulation source and run `run all` once).

### 2.4 Throughput and resources (measured post-implementation reports on KR260, 2026-11-11)

- **Throughput & latency (measured in E8):** Ingress and egress buses are 64 bits @ 100 MHz (6.4 Gbit/s peak). The minimum hardware pipeline delay from last-beat arrival to first-beat egress is **50 ns (5 clocks)** for unshaped classes and **100 ns (10 clocks)** for ATS-shaped classes. Measured sustained core egress throughput is **5.13 Gbit/s** for 64 B frames and **6.32 Gbit/s** for 1500 B frames.
- **Timing summary (`xck26-sfvc784-2LV-c`, `pl_clk0 = 100 MHz`, 10.0 ns period):**
  - **Setup:** WNS = **+3.855 ns**, TNS = **0.000 ns**, 0 / 48,644 failing endpoints ($T_{\text{crit}} = 6.145\text{ ns} \Rightarrow f_{\max} \approx 162.7\text{ MHz}$).
  - **Hold:** WHS = **+0.012 ns**, THS = **0.000 ns**, 0 / 48,644 failing endpoints.
  - **Pulse Width:** WPWS = **+3.500 ns**, TPWS = **0.000 ns**, 0 / 14,732 failing endpoints.
- **Power summary:** Total On-Chip Power = **2.789 W** (dominated by Zynq UltraScale+ PS8), Junction Temperature = **31.5 °C**, Thermal Margin = **53.5 °C (22.8 W)**, Effective $\theta_{\text{JA}} = 2.3\,^\circ\text{C/W}$.
- **Post-implementation hierarchical resource utilization (`ats_kr260_wrapper`):**

| Hierarchy Instance | Module / IP | CLB LUTs (117,120) | LUT as Logic (117,120) | LUT as Memory (57,600) | CLB Regs / FFs (234,240) | CARRY8 (14,640) | F7 / F8 Muxes | CLBs (14,640) | BRAM 36Kb (144) | DSP48E2 (1,248) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`ats_kr260_wrapper` (Total)** | **Full Overlay** | **8,971 (7.66%)** | **7,441 (6.35%)** | **1,530 (2.66%)** | **12,316 (5.26%)** | **209** | **242 / 64** | **1,986** | **32.5 (22.57%)** | **3 (0.24%)** |
| └─ **`ats_axi_0` (`inst`)** | **ATS 802.1Qcr IP** | **3,754 (3.21%)** | **3,066 (2.62%)** | **688 (1.19%)** | **4,465 (1.91%)** | **169** | **235 / 64** | **921** | **29.5 (20.49%)** | **3 (0.24%)** |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_core` | `ats_top` (802.1Qcr core) | 3,418 (2.92%) | 2,730 (2.33%) | 688 (1.19%) | 4,135 (1.77%) | 161 | 193 / 64 | 881 | 18.0 (12.50%) | 3 (0.24%) |
| &nbsp;&nbsp;&nbsp;&nbsp;├─ `u_ev_fifo` | `ats_sync_fifo` (1024×403b) | 236 (0.20%) | 236 (0.20%) | 0 (0.00%) | 23 (0.01%) | 4 | 42 / 0 | 74 | 11.5 (7.99%) | 0 (0.00%) |
| &nbsp;&nbsp;&nbsp;&nbsp;└─ *(AXI-Lite glue)* | `ats_axi` regs / mux | 100 (0.09%) | 100 (0.09%) | 0 (0.00%) | 307 (0.13%) | 4 | 0 / 0 | — | 0.0 (0.00%) | 0 (0.00%) |
| └─ `axi_dma_0` | AXI Direct Memory Access | 1,695 (1.45%) | 1,567 (1.34%) | 128 (0.22%) | 2,471 (1.05%) | 32 | 5 / 0 | 379 | 3.0 (2.08%) | 0 (0.00%) |
| └─ `axi_smc` | HP0 SmartConnect (64-bit) | 2,182 (1.86%) | 1,558 (1.33%) | 624 (1.08%) | 3,881 (1.66%) | 0 | 0 / 0 | 476 | 0.0 (0.00%) | 0 (0.00%) |
| └─ `ps8_0_axi_periph` | HPM0 AXI Interconnect | 1,328 (1.13%) | 1,239 (1.06%) | 89 (0.15%) | 1,466 (0.63%) | 8 | 2 / 0 | 278 | 0.0 (0.00%) | 0 (0.00%) |
| └─ `rst_ps8_0_99M` | Processor System Reset | 15 (0.01%) | 14 (0.01%) | 1 (0.00%) | 33 (0.01%) | 0 | 0 / 0 | 7 | 0.0 (0.00%) | 0 (0.00%) |

---

## 3. Board-level architecture

```
                     Zynq UltraScale+ PS (A53 Linux + PYNQ)
          M_AXI_HPM0_FPD |                                ^ S_AXI_HP0_FPD (DDR)
                         v                                |
                  +-------------+                  +-------------+
                  | SmartConnect|                  | SmartConnect|
                  +-------------+                  +-------------+
                    |         |                      ^         ^
          AXI-Lite  |         | AXI-Lite      M_AXI_MM2S   M_AXI_S2MM
                    v         v                      |         |
          +-----------------+ +-----------------------------------+
          |  ats_axi_0      | |            axi_dma_0              |
          |  (registers,    | |  MM2S (DDR -> stream)  S2MM       |
          |  event FIFO)    | +-----------------------------------+
          |   +---------+   |        | M_AXIS_MM2S       ^ S_AXIS_S2MM
          |   | ats_top |<--+--------+                   |
          |   |         |---+--------------- m_axis ------+  (or internal sink, CTRL.OUT_SINK)
          |   +---------+   |
          +-----------------+
 pl_clk0 = 100 MHz to everything, proc_sys_reset from pl_resetn0
```

How one experiment runs:
1. Python builds one buffer with all test frames (headers, release times, seq numbers).
2. Python configures the flows through AXI-Lite, starts **one** MM2S transfer, then writes `PACE_START`.
3. The pacer lets each frame in at its release time; the ATS stamps arrival, computes eligibility,
   queues, selects and "transmits" through the 1 Gbit/s link model.
4. One **event** per frame is pushed into the event FIFO inside the wrapper.
5. Python reads the events and gets exact hardware timestamps for every frame.
   It compares them with a Python golden model and plots the results.

The output frames go to an internal sink (`OUT_SINK = 1`, recommended for timing experiments)
or to S2MM (`OUT_SINK = 0`, to check payload integrity, see 9.6).

---

## 4. Step A: new Vivado project and sources (about 20 min)

1. Create `D:/Vivado_projects/ATS_KR260/` with the subfolders `rtl/`, `sim/`, `ip_repo/`, `sw/`.
2. Copy the 6 design files from `phase2_fpga_rtl_backup/` into `rtl/` and `tb_ats_top.v` into `sim/`.
   (Keep `phase2_fpga_rtl_backup/` as the reviewed reference.)
3. Vivado → *Create Project* `ATS_KR260` → RTL project → *Boards* tab → **Kria KR260 Robotics Starter Kit**
   (part `xck26-sfvc784-2LV-c`). If Vivado asks for *Connections*, connect the KR260 carrier card
   to the SOM connectors (SOM240_1 / SOM240_2).
4. Add `rtl/*.v` as design sources and `sim/tb_ats_top.v` as a simulation source; simulation top = `tb_ats_top`.
5. Run the behavioural simulation and `run all`.

**Done when:** the console ends with `ALL CHECKS PASSED` (the same table as 2.3).

---

## 5. Step B: AXI-Lite wrapper `ats_axi.v` (main RTL task for tomorrow)

> **Status 2026-11-10:** written and verified. Files: `phase2_step_B/ats_axi.v` and `phase2_step_B/tb_ats_axi.v`
> (`ALL WRAPPER CHECKS PASSED` in Icarus and xsim). Click-by-click instructions for steps B-F are in
> `phase2_step_B/GUIDE_STEP_B_TO_F.md`.

A Verilog-2001 top level that is packaged as the IP. It instantiates `ats_top` and adds:
an AXI4-Lite slave, the register file, command pulses, a soft reset, the event FIFO, and the output sink.

### 5.1 Ports (these names let the IP packager detect the interfaces automatically)

```
aclk, aresetn
s_axi_awaddr[7:0] s_axi_awvalid s_axi_awready s_axi_wdata[31:0] s_axi_wstrb[3:0]
s_axi_wvalid s_axi_wready s_axi_bresp[1:0] s_axi_bvalid s_axi_bready
s_axi_araddr[7:0] s_axi_arvalid s_axi_arready s_axi_rdata[31:0] s_axi_rresp[1:0]
s_axi_rvalid s_axi_rready
s_axis_tdata[63:0] s_axis_tkeep[7:0] s_axis_tlast s_axis_tvalid s_axis_tready
m_axis_tdata[63:0] m_axis_tkeep[7:0] m_axis_tlast m_axis_tvalid m_axis_tready
```
`ats_top` parameters: defaults (HDR_MODE = 1, CLK_PERIOD_NS = 10). Tie `s_axis_tuser` to 0.

### 5.2 Register map (32-bit registers, byte offsets)

| Offset | Name | Access | Content |
|---|---|---|---|
| 0x00 | ID | RO | `0x41545302` ("ATS", version 2) |
| 0x04 | CTRL | RW | `[3:0]` ATS_EN class mask (reset `0xC`), `[8]` PACE_EN, `[9]` OUT_SINK (1 = output discarded inside, tready = 1; 0 = to S2MM; reset 1), `[16]` EV_EN (capture events, reset 1). Reset value `0x0001020C` |
| 0x08 | LINK | RW | `[7:0]` link ns per byte (8 = 1 Gbit/s, 0 = off; reset 8) |
| 0x0C | CMD | WO | self-clearing one-clock pulses: `[0]` CFG_COMMIT (→ `cfg_we`), `[1]` PACE_START, `[2]` EV_CLEAR (empty the event FIFO, clear EV_LOST), `[31]` SOFT_RESET (holds `ats_top` in reset for 16 clocks: time, queues, flow state and counters are cleared, **flows must be configured again**; AXI registers keep their values) |
| 0x10 | CFG_FLOW | RW | `[3:0]` flow to configure |
| 0x14 | CFG_GROUP | RW | `[2:0]` scheduler group |
| 0x18 | CFG_NS_PER_BYTE | RW | Q16.16, `ceil(8000 * 65536 / CIR_Mbps)`, 0 = flow not shaped |
| 0x20/0x24 | CFG_E2F_LO/HI | RW | EmptyToFullDuration ns = `(CBS * ns_per_byte_q) >> 16` |
| 0x28/0x2C | CFG_MAXRES_LO/HI | RW | MaxResidenceTime ns |
| 0x40/0x44 | NOW_LO/HI | RO | `now_ns`; **reading LO latches HI**, so read LO first |
| 0x48/0x4C | PACE_T0_LO/HI | RO | absolute time of release time 0 |
| 0x50 | RX_COUNT | RO | frames received |
| 0x54 | TX_COUNT | RO | frames sent |
| 0x58 | DROP_COUNT | RO | MaxResidenceTime discards |
| 0x5C | STATUS | RO | `[0]` link_busy, `[1]` ev_empty, `[2]` ev_full, `[3]` s_axis_tvalid, `[4]` s_axis_tready (debug) |
| 0x60 | EV_LEVEL | RO | number of events in the FIFO |
| 0x64 | EV_LOST | RO | events lost because the FIFO was full |
| 0x80 | EV_INFO | RO | head event: `[0]` valid (= !empty), `[1]` drop, `[3:2]` class, `[31:16]` length |
| 0x84/0x88 | EV_HDR0 LO/HI | RO | first beat (test header) |
| 0x8C/0x90 | EV_HDR1 LO/HI | RO | second beat (`[47:32]` = seq) |
| 0x94/0x98 | EV_ARRIVAL LO/HI | RO | ArrivalTime (absolute ns) |
| 0x9C/0xA0 | EV_ELIG LO/HI | RO | EligibilityTime |
| 0xA4/0xA8 | EV_TXSTART LO/HI | RO | first beat on m_axis |
| 0xAC/0xB0 | EV_TXEND LO/HI | RO | end on the modelled link |
| 0xC0 | EV_POP | WO | any write pops the head event |

Configuring one flow: write CFG_FLOW, CFG_GROUP, CFG_NS_PER_BYTE, CFG_E2F_LO/HI and
CFG_MAXRES_LO/HI, then write CMD = 1.

### 5.3 Implementation notes for the wrapper

- AXI-Lite: one transaction at a time is enough. Accept a write when **both** AWVALID and WVALID
  are high (AWREADY and WREADY high for one clock), then BVALID until BREADY. For a read,
  ARREADY for one clock, then RVALID with registered data until RREADY. BRESP/RRESP = 0. WSTRB can
  be ignored; PYNQ always writes whole 32-bit words.
- The event FIFO is `ats_sync_fifo` with `WIDTH = 1+2+16+6*64 = 403`, `DEPTH = 1024`,
  `RAM_STYLE = "block"`. Write when `ev_valid && EV_EN && !full`; otherwise increment EV_LOST.
  The `EV_*` registers read the FIFO `dout` directly (FWFT), and EV_POP drives `rd_en` for one clock.
- `ats_top.rst_n = aresetn && !soft_reset_active`.
- OUT_SINK: `ats_top.m_axis_tready = OUT_SINK ? 1 : m_axis_tready`, and `m_axis_tvalid = OUT_SINK ? 0 : ats m_axis_tvalid`.
- Everything is in one clock domain (`aclk` = pl_clk0), so no CDC is needed.

### 5.4 Wrapper testbench `sim/tb_ats_axi.v`

Re-use the frame generator of `tb_ats_top.v`, plus AXI-Lite `axil_write(addr, data)` and `axil_read(addr, data)` tasks.
Test: read ID → configure flows 0,4,5,7,8 through registers → send the Part A buffer → PACE_START
→ wait → read EV_LEVEL → pop all 22 events and compare with the 2.3 table. Also test SOFT_RESET and EV_CLEAR.

**Done when:** the wrapper testbench passes in xsim and gives the same 22 eligibility times.

---

## 6. Step C: package the IP (about 20 min)

Recommended: package the wrapper as an IP. For quick experiments, a BD *module reference*
(right-click the canvas → *Add Module* → `ats_axi`) also works and needs no packaging.

1. In project `ATS_KR260`: set `ats_axi` as the design top.
2. *Tools → Create and Package New IP → Package your current project* → IP location `ATS_KR260/ip_repo/ats_axi_1.0`.
3. In the IP Packager:
   - *Identification*: name `ats_axi`, vendor `user.org`, library `user`, version 1.0, display name "ATS 802.1Qcr".
   - *Ports and Interfaces*: check the auto-inferred interfaces:
     `s_axi` (aximm slave), `s_axis` (axis slave), `m_axis` (axis master), `aclk` (clock), `aresetn` (reset, active low).
     If a bus is missing, use *Auto Infer Interface*. Open the `aclk` interface → Parameters →
     `ASSOCIATED_BUSIF = s_axi:s_axis:m_axis` and `ASSOCIATED_RESET = aresetn`.
   - *Addressing and Memory*: memory map for `s_axi`, range 4K (`s_axi_awaddr` is 8 bits wide; 4K is the minimum BD range).
   - *File Groups*: only the 7 design `.v` files (the testbenches are not part of the IP).
   - *Review and Package → Package IP*.
4. Later RTL changes: edit → *Re-Package IP* → in the BD project, *Report IP Status → Upgrade Selected*.

**Done when:** the IP Catalog shows "ATS 802.1Qcr" under *User Repository*.

---

## 7. Step D: block design and bitstream (about 1 h, mostly tool run time)

Create a second project **`ATS_KR260_BD`** (same KR260 board), or a block design in the same project
after packaging. Add `ATS_KR260/ip_repo` under *Settings → IP → Repository*.

1. *Create Block Design* `ats_kr260` (the bitstream and `.hwh` file names come from this name).
2. Add **Zynq UltraScale+ MPSoC** → *Run Block Automation* (apply board preset: DDR, MIO, clocks).
3. Double-click the PS:
   - *PS-PL Configuration → PS-PL Interfaces → Master*: **M_AXI_HPM0_FPD** on (disable HPM1_FPD and HPM0_LPD if they are on).
   - *Slave*: **S_AXI_HP0_FPD** on (data width 64 or 128).
   - *Clock Configuration → Output Clocks → PL Fabric Clocks*: **PL0 = 100 MHz** (the others off).
   - *PS-PL Configuration → General → Interrupts*: PL to PS **IRQ0[0-7]** on (for the DMA interrupts).
4. Add **AXI Direct Memory Access** (`axi_dma_0`):
   - **Enable Scatter Gather Engine: OFF** (simple mode, as PYNQ's DMA driver expects).
   - Width of Buffer Length Register: **26** (up to 64 MB per transfer).
   - Address Width: 32 (default). If `buffer.physical_address` on the board is ever above
     0xFFFFFFFF, rebuild with 64; PYNQ handles both.
   - Read channel (MM2S): on, Stream Data Width **64**, Max Burst Size 64.
   - Write channel (S2MM): on, Stream Data Width **64**, Max Burst Size 64.
5. Add the **ATS 802.1Qcr** IP (`ats_axi_0`).
6. Connect the streams: `axi_dma_0/M_AXIS_MM2S → ats_axi_0/s_axis`, `ats_axi_0/m_axis → axi_dma_0/S_AXIS_S2MM`.
7. *Run Connection Automation* (select all):
   - `ats_axi_0/s_axi` and `axi_dma_0/S_AXI_LITE` → master `M_AXI_HPM0_FPD` (SmartConnect is added).
   - `axi_dma_0/M_AXI_MM2S` and `M_AXI_S2MM` → slave `S_AXI_HP0_FPD`.
   - Clocks: everything on `pl_clk0`; a `proc_sys_reset` is added (`peripheral_aresetn` → aresetn pins).
8. Interrupts: add a **Concat** (2 inputs): `mm2s_introut`, `s2mm_introut` → `pl_ps_irq0`.
9. *Address Editor*: assign all (typically `ats_axi_0` at 0xA000_0000 and `axi_dma_0` at 0xA001_0000).
   PYNQ reads the addresses from the `.hwh`, so the exact values do not matter.
10. *Validate Design* (F6) → no errors (warnings about unconnected optional pins are fine).
11. Optional debug: right-click the `s_axis`/`m_axis` nets → *Debug* → *Run Connection Automation*
    (System ILA, 1024 samples, clock pl_clk0). Use it only if something on the board does not work.
    Leave it out of the final design used for the resource numbers.
12. *Sources → right-click BD → Create HDL Wrapper* (let Vivado manage) → *Generate Bitstream*.
    No XDC with pins is needed (the design uses no PL I/O).
13. Collect the reports for the thesis: *Open Implemented Design → Report Utilization*,
    *Report Timing Summary* (check **WNS ≥ 0**, **WHS ≥ 0**), *Report Power*. Save screenshots/text.
14. Collect the overlay files (the same base name is required for PYNQ):
    - `ATS_KR260_BD.runs/impl_1/ats_kr260_wrapper.bit` → copy to `sw/ats.bit`
    - `ATS_KR260_BD.gen/sources_1/bd/ats_kr260/hw_handoff/ats_kr260.hwh` → copy to `sw/ats.hwh`
    - (with ILA) `ATS_KR260_BD.runs/impl_1/ats_kr260_wrapper.ltx` → `sw/ats.ltx`
    - Optional archive: *File → Export → Export Hardware* (include bitstream) → `ats_kr260.xsa`.

**Done when:** the bitstream exists, timing is met, and `sw/ats.bit` + `sw/ats.hwh` are ready.

---

## 8. Step E: put the overlay on the board

```bash
# from the PC (PowerShell or Git Bash)
ssh ubuntu@<board-ip> "mkdir -p ~/ats"
scp sw/ats.bit sw/ats.hwh ubuntu@<board-ip>:~/ats/

# on the board: make the files visible to Jupyter (its root is /root/jupyter_notebooks on Kria-PYNQ)
sudo mkdir -p /root/jupyter_notebooks/ats
sudo cp ~/ats/ats.* /root/jupyter_notebooks/ats/
```

Working styles (both use the same Python files):
- **Jupyter in the browser** (`http://<board-ip>:9090/lab`) for interactive runs and plots.
- **VS Code Remote-SSH** for editing `ats_driver.py` / scripts. PYNQ needs root, so run scripts as
  `sudo bash -c 'source /etc/profile.d/pynq_venv.sh && cd /root/jupyter_notebooks/ats && python3 run_phase1.py'`.

Smoke test (Jupyter cell, or a script):
```python
from pynq import Overlay, allocate
import numpy as np
ol  = Overlay('/root/jupyter_notebooks/ats/ats.bit')
print(ol.ip_dict.keys())                 # expect 'ats_axi_0', 'axi_dma_0'
ats = ol.ats_axi_0                       # DefaultIP: ats.read(off), ats.write(off, val)
dma = ol.axi_dma_0
print(hex(ats.read(0x00)))               # 0x41545302
t1 = ats.read(0x40); t2 = ats.read(0x40); print(t2 - t1)   # time is running (ns)
```
**Done when:** the ID reads `0x41545302` and NOW increases.

---

## 9. Step F: experiments on the board (Python)

Put these in `sw/ats_driver.py` (helper class) and `sw/*.ipynb` / `sw/run_*.py`.

### 9.1 Driver helpers (outline)

```python
NS_CLK = 10
def q16(cir_mbps):            return -(-8000 * 65536 // cir_mbps)       # ceil
def e2f(cbs, npb_q):          return (cbs * npb_q) >> 16

class ATS:
    def __init__(s, ip, dma): s.ip, s.dma = ip, dma
    def w64(s, off, v):       s.ip.write(off, v & 0xFFFFFFFF); s.ip.write(off+4, v >> 32)
    def r64(s, off):          lo = s.ip.read(off); return lo | (s.ip.read(off+4) << 32)
    def flow(s, f, cir, cbs, maxres_ns, group):
        q = q16(cir) if cir else 0
        s.ip.write(0x10, f); s.ip.write(0x14, group); s.ip.write(0x18, q)
        s.w64(0x20, e2f(cbs, q)); s.w64(0x28, maxres_ns); s.ip.write(0x0C, 1)
    def events(s):
        out = []
        while s.ip.read(0x80) & 1:
            info = s.ip.read(0x80)
            out.append(dict(drop=(info>>1)&1, cls=(info>>2)&3, len=info>>16,
                            hdr0=s.r64(0x84), seq=(s.r64(0x8C)>>32)&0xFFFF,
                            arr=s.r64(0x94), elig=s.r64(0x9C),
                            start=s.r64(0xA4), end=s.r64(0xAC)))
            s.ip.write(0xC0, 1)
        return out

def build(frames):            # frames: list of (seq, flow, cls, length, arrival_ns or None)
    words = []
    for seq, fl, c, L, arr in frames:
        nb  = (L + 7) // 8
        rel = 0 if arr is None else arr - (nb - 1) * NS_CLK
        w = np.empty(nb, dtype=np.uint64)
        w[0] = L | (fl << 16) | (c << 24) | (rel << 32)
        w[1:] = (0xA5A5 << 48) | (seq << 32) | np.arange(1, nb, dtype=np.uint64)
        words.append(w)
    return np.concatenate(words)
```

The run sequence for one experiment:
```python
ats.ip.write(0x0C, 1 << 31)                  # SOFT_RESET (clean time, queues, counters)
ats.ip.write(0x0C, 1 << 2)                   # EV_CLEAR
ats.ip.write(0x04, 0xC | (1<<8) | (1<<9) | (1<<16))   # ATS classes 2,3; pacer; sink; events
ats.ip.write(0x08, 8)                        # 1 Gbit/s link model
for (f, cir, cbs, mr, g) in FLOWS: ats.flow(f, cir, cbs, mr, g)
time.sleep(0.01)                             # > max CBS/CIR, so every bucket is full
data = build(FRAMES)
buf  = allocate(shape=(len(data),), dtype=np.uint64); buf[:] = data; buf.flush()
dma.sendchannel.transfer(buf)                # the frames wait at the pacer
ats.ip.write(0x0C, 1 << 1)                   # PACE_START -> time 0
dma.sendchannel.wait()
time.sleep(max_release_s + 0.01)
t0 = ats.r64(0x48); ev = ats.events()        # times relative to t0 = ev[...] - t0
```

### 9.2 Golden model (Python, the same integer arithmetic as the RTL)

For every frame in arrival order (sort the events by `arr`), use the 802.1Qcr algorithm from `README.md` §3 with
`LengthRecoveryDuration = (len * q) >> 16`, `EmptyToFull = (CBS * q) >> 16`, every bucket full at the start
(for each flow, set `BucketEmptyTime = arrival_of_that_flow's_first_frame - EmptyToFull`), and
`GroupEligibilityTime = 0` for every group.
Feed it the **measured** `arr` values. Check that `elig` and `drop` match **exactly** for every frame.
Also check `start >= elig`, the link never overlaps, and strict priority.

### 9.3 Experiment list (the results for the report)

| # | Experiment | Expected / what to show |
|---|---|---|
| E1 | **Phase 1 scenario on hardware** (same 22 frames, same arrival times as 2.3) | Table identical to the simulation (eligibility exact, tx start within ~100 ns). Main "hardware = simulation" result. |
| E2 | Shaping curve: flow 0, CIR 100 Mbit/s, CBS 1500 B, burst of 50 × 1000 B | Cumulative eligible bytes vs time stay under `CBS + CIR·t`; frames spaced 80 µs after the CBS burst. Plot it. |
| E3 | CIR/CBS sweep (CIR 50/100/200/500 Mbit/s, CBS 1500/3000/6000 B) | Measured long-term rate = CIR (error < 0.1%); burst size = CBS |
| E4 | MaxResidenceTime sweep (20..500 µs) on a fixed overload | Drop ratio vs MaxResidenceTime, and that the maximum held time never exceeds MaxResidenceTime |
| E5 | Scheduler group: 2-4 flows in one group vs separate groups | Within a group there is no overtaking; GroupEligibilityTime adds delay |
| E6 | Mixed classes: ATS class 3 + best-effort class 0 at high load | Latency histogram per class, strict priority, non-ATS traffic not shaped |
| E7 | Random traffic (1000s of frames, random flows/lengths/gaps) + golden model | 100% exact match of eligibility/drop over all frames |
| E8 | Processing latency/throughput: link model off (`LINK = 0`), unshaped burst | Pipeline delay (≈ 10 clocks = 100 ns) and core throughput (several Gbit/s) |

Save every run as CSV (`seq, flow, cls, len, arr, elig, start, end, drop`, relative to `t0`)
and copy it to the PC (`scp`) for plots in the report.

### 9.4 What each register setting is for

- `PACE_EN = 1` for repeatable experiments (E1-E7); `PACE_EN = 0` sends the buffer as fast as the DMA can (E8).
- `OUT_SINK = 1` for all timing experiments; S2MM would add Python-dependent backpressure.
- `LINK = 8` (1 Gbit/s) to compare with Phase 1; `LINK = 0` to measure the core alone.

### 9.5 Limits to remember

- The pacer's release time is 32 bits of ns (at most about 4.29 s after PACE_START).
- At most 1024 events are buffered; read them during long runs or keep a run under 1024 frames (check EV_LOST = 0).
- Data FIFO per class = 16 KB. If a class is held for a long time, ingress applies backpressure and arrivals
  are delayed (they are still timestamped correctly). Avoid more than about 10 queued 1500 B frames per class
  if you want exact release times.

### 9.6 Data-integrity check (S2MM, **verified on KR260, 2026-11-12**) — `sw/run_s2mm.py`

Set `OUT_SINK = 0` and `LINK = 0`. For each frame: start `dma.recvchannel.transfer(rxbuf)` (one frame per transfer,
because every output frame ends with tlast), send it, `recvchannel.wait()`, and compare the payload with the
input. This shows that the data path is correct end to end. Timing results come from the event records, not from this run.

**Measured result on KR260 (`sw/run_s2mm.py` → `S2MM END-TO-END DATAPATH RESULT: ALL PASS`):**
- **`S2MM T1` (payload integrity across sizes, `OUT_SINK=0, LINK=0`):** 6 frames (`64, 128, 256, 512, 1000, 1504 B`, i.e., `8, 16, 32, 64, 125, 188` 64-bit beats) sent in one MM2S transfer and received one-by-one via S2MM; 100% bit-exact payload match, `RX=6, TX=6, DROP=0, events=6`.
- **`S2MM T2` (shaping + MaxResidenceTime drop + strict priority on S2MM, `OUT_SINK=0, PACE_EN=1`):** 6 frames sent (`[1, 2, 3, 4]` in Class 2 Flow 0 with `MaxRes=50 us`, `[6]` in Class 3 Flow 8, `[5]` in Class 2 Flow 0); Frames 3 & 4 dropped by `MaxResidenceTime` and drained internally without asserting `m_axis_tvalid`; Frame 6 (Class 3) overtakes held Frame 2 (Class 2); S2MM receives the 4 surviving frames in exact order **`[1, 6, 2, 5]`** with 100% payload match (`RX=6, TX=4, DROP=2, events=6`).

---

## 10. Milestones and Measured Hardware Results

| # | Milestone | Status | Summary / Measured Result |
|---|---|---|---|
| M0 | Reviewed RTL simulates | **Done (2026-11-10)** | `ALL CHECKS PASSED` in Vivado 2022.1 xsim and Icarus (section 2.3) |
| M1 | New project + RTL sim on the KR260 part | **Done (2026-11-11)** | `ATS_KR260.xpr` (`xck26-sfvc784-2LV-c`), `tb_ats_top` → `ALL CHECKS PASSED` |
| M2 | `ats_axi.v` + `tb_ats_axi.v` | **Done (2026-11-11)** | T1–T5 wrapper simulation → `ALL WRAPPER CHECKS PASSED` |
| M3 | IP packaged | **Done (2026-11-11)** | `user.org:user:ats_axi:1.0` ("ATS 802.1Qcr") packaged in `ip_repo` |
| M4 | Block design + bitstream | **Done (2026-11-11)** | WNS = +3.855 ns, WHS = +0.012 ns, 0 failing endpoints; `ats_axi_0` uses 3,754 LUTs (3.21%), 4,465 FFs (1.91%), 29.5 BRAM36 (20.49%), 3 DSPs (section 2.4) |
| M5 | Overlay on the board | **Done (2026-11-11)** | `ID = 0x41545302`, `CTRL = 0x1020c`, `LINK = 8`, `STATUS = 0x12`, `pl_clk0 = 99.999 MHz` |
| M6 | E1 on hardware | **Done (2026-11-11)** | All 22 frames match Phase 1 & xsim (`RX=22, TX=20, DROP=2`), `E1 RESULT: ALL PASS` (`sw/results/e1_hw.csv`) |
| M7 | E2-E8 + plots | **Done (2026-11-12)** | 31 runs across E2–E8, **0 golden-model mismatches**, all invariants pass; CSVs/JSONs in `sw/results/` and PDF/PNG plots in `sw/results/figures/` |
| M8a | S2MM end-to-end datapath check | **Done (2026-11-12)** | `sw/run_s2mm.py` → `T1: PASS` (64..1504 B bit-exact), `T2: PASS` (order `[1, 6, 2, 5]`, drops `[3, 4]` suppressed on `m_axis`, `RX=6, TX=4, DROP=2`) |
| M8b | Optional: Vivado System ILA capture | **Next (tomorrow)** | Probe `s_axis`, `m_axis`, `s_axi` in `ats_kr260.bd`, capture hardware waveforms over J4 JTAG (see `GUIDE_STEP_B_TO_F.md` Step G) |

### 10.1 Summary of Measured KR260 Hardware Results (E1–E8)

All raw event logs and JSON summaries are archived in `sw/results/` (mirrored in `results/`), with publication figures in `sw/results/figures/`:

| Exp. | Figure File | Hardware Result on Kria KR260 |
|---|---|---|
| **E1** | `E1_hw_timeline.pdf` | 22-frame Phase 1 benchmark: 100% exact eligibility times and drops (frames 11, 12); `tx_start` matches xsim to the 10 ns clock tick (`RX=22, TX=20, DROP=2`). |
| **E2** | `E2_shaping_curve.pdf` | 50 × 1000 B burst at CIR = 100 Mbit/s: 1 frame (CBS = 1500 B) or 3 frames (CBS = 3000 B) pass immediately; steady-state spacing is **80,000 ns** (expected 80,000 ns); token-bucket envelope excess = **0.0 B**. |
| **E3** | `E3_cir_cbs_sweep.pdf` | 12-run sweep across CIR $\in \{50, 100, 200, 500\}$ Mbit/s and CBS $\in \{1500, 3000, 6000\}$ B: long-term rate error = **0.000%** across all 12 runs; burst size = **1000, 3000, 6000 B** (exact $\lfloor\text{CBS}/1000\rfloor \times 1000$). |
| **E4** | `E4_maxres.pdf` | $\text{MaxResidenceTime} \in \{20, 50, 100, 200, 300, 500\}\,\mu\text{s}$ at CIR = 100 Mbit/s, CBS = 3000 B (800 Poisson frames/run): at **90 Mbit/s** offered, drops fall smoothly from **11.9%** ($20\,\mu\text{s}$) to **0.6%** ($500\,\mu\text{s}$); at **150 Mbit/s** overload, drops go from **31.8%** to **28.1%**. Max held time of sent frames never exceeds $\text{MaxResidenceTime}$ (e.g. $19.81, 49.63, 99.72, 199.98, 299.90, 499.82\,\mu\text{s}$). |
| **E5** | `E5_groups.pdf` | 4 flows (24 frames): shared group `[0,0,0,0]` has **0 eligibility overtakes** and **0 tx overtakes** (last elig $823.0\,\mu\text{s}$); mixed `[0,1,0,1]` has 1 eligibility overtake; separate groups `[0,1,2,3]` have **8 overtakes** (last elig $563.0\,\mu\text{s}$). |
| **E6** | `E6_latency_per_class.pdf` | 816 Poisson frames across 4 classes (749 Mbit/s link load): best-effort classes 0 & 1 unshaped (`elig == arr`, 0 drops). Post-eligibility queueing delay strictly follows priority: Class 3 mean **2.29 µs** (p99 **10.10 µs**, max **11.14 µs**), Class 2 mean **4.91 µs** (p99 **13.11 µs**), Class 1 mean **5.04 µs** (p99 **31.59 µs**), Class 0 mean **12.63 µs** (p99 **64.79 µs**). |
| **E7** | `E7_random_vs_golden.pdf` | 4 seeds × 1,000 random frames (64–1500 B, random flow configs/groups): **4,000 / 4,000 frames (100.00%)** match the Python golden model in both eligibility time and drop decision (102, 185, 409, 319 shaped frames; 18, 12, 50, 165 drops). |
| **E8** | `E8_latency_throughput.pdf` | Unpaced 200-frame bursts (`LINK = 0`) across 64..1500 B: minimum pipeline latency is **50 ns (5 clocks)** for unshaped Class 0 and **100 ns (10 clocks)** for ATS Class 3; sustained egress throughput scales from **5.13 Gbit/s** (64 B) to **6.32 Gbit/s** (1500 B) out of the 6.40 Gbit/s bus limit. |

---

## 11. Fallback: pure Linux without PYNQ

Use this only if PYNQ is not usable. It needs more work:
1. Convert the bitstream: `bootgen -arch zynqmp -image bit.bif -process_bitstream bin` → `ats.bit.bin`.
2. Write a device-tree overlay `ats.dtbo` (fpga-region + the AXI DMA node + the `ats_axi` node as
   `generic-uio`), plus `shell.json` (`{"shell_type": "XRT_FLAT", "num_slots": "1"}`).
3. `sudo mkdir /lib/firmware/xilinx/ats && sudo cp ats.bit.bin ats.dtbo shell.json /lib/firmware/xilinx/ats/`
4. `sudo xmutil unloadapp && sudo xmutil loadapp ats`.
5. Access the registers with `mmap` on `/dev/uioX` (or `/dev/mem` at 0xA000_0000) from C/Python, and drive the DMA
   with its registers directly (MM2S_DMACR 0x00, MM2S_SA 0x18, MM2S_LENGTH 0x28) using a physically contiguous
   buffer (`u-dma-buf` kernel module).

---

## 12. Optional stretch: real Ethernet through the PL ports

This is **not required** to show the ATS working in real time on the FPGA. Do it only after M7.
- It needs an Ethernet MAC in the PL for the KR260's PL RGMII ports. Options: the open-source
  `verilog-ethernet` 1G RGMII MAC (Alex Forencich), or AMD's Tri-Mode Ethernet MAC (licence/evaluation needed).
- RTL changes: `HDR_MODE = 0` with a small parser (VLAN PCP → class, a stream-identification table → flow);
  **drop on a full queue** instead of backpressure (a MAC cannot be paused); a clock-domain-crossing FIFO
  (RGMII 125 MHz ↔ 100 MHz fabric).
- **Cables**: then you need **2 or 3 cables**. J10C ↔ router stays for SSH. J10B (PL, Ethernet 2) ↔ the
  traffic source (PC NIC/USB adapter). J10A (PL, Ethernet 3) carries the output; a loopback cable
  J10A → J10D (the second PS port) lets Linux capture the output with `tcpdump`. PC timestamps are only accurate to µs, so the hardware event
  records stay the main measurement.

---

## 13. Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `Overlay()` cannot find the `.hwh` | `.bit` and `.hwh` must have the **same base name** in the same folder |
| `Overlay()` fails / device busy | `sudo xmutil unloadapp`; run Python as root (PYNQ venv) |
| `dma.sendchannel.wait()` never returns | PACE_EN = 1 but PACE_START was not written; or a class FIFO is full because frames are not eligible yet (wait longer); check STATUS `[3]`/`[4]` |
| All frames in class 0 / flow 0 | Header packed wrongly (check little-endian `uint64` and field positions, 2.2) |
| Frames merge into one | Header length wrong, or frames not 8-byte aligned in the buffer |
| Eligibility does not match the golden model | Golden model not using `ceil` Q16.16 / `>> 16` truncation; buckets not full at the start (wait > CBS/CIR after configuring) |
| No events | CTRL.EV_EN = 0, or EV_LOST > 0 (FIFO overflow) |
| Times are 1% off | Check the real PL clock: `from pynq.ps import Clocks; Clocks.fclk0_mhz` (should be 100) |
| Fan always at full speed | Normal: by default it runs at a constant speed; speed control would need a PWM on a PL pin (UG1092), which this design does not include |
| Board unreachable after a hung overlay | Power-cycle; use the UART console to see the boot log |

---

## 14. Notes for an AI agent continuing this work

- Keep to **Verilog-2001** and Vivado 2022.1. Deliver only the files that were asked for (no extra models or scripts in the repo).
- The student often prefers to **write the code first** and have it reviewed. For a new RTL block
  (e.g. `ats_axi.v`), ask before writing a full implementation unless asked directly.
- Explain new concepts slowly, one at a time, in plain language.
- The reviewed core in `phase2_fpga_rtl_backup/` is verified (section 2.3). If you change it, re-run
  `tb_ats_top.v`; the 22 eligibility times must not change.
- Do not change the Phase 1 project (`ATS_RP.xpr`, ZedBoard part); Phase 2 uses new projects.
- Bit-exactness rules shared by RTL, testbench and Python: `ns_per_byte_q = ceil(8000·2^16 / CIR_Mbps)`,
  `EmptyToFull = (CBS·q) >> 16`, `LengthRecovery = (len·q) >> 16`, times in integer ns, 10 ns clock.
