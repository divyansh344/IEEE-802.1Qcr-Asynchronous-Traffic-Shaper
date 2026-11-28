# AMD Kria KR260 FPGA Build, IP Packaging & Deployment Guide

This guide walks step by step through adding the AXI4-Lite/AXI4-Stream wrapper (`rtl/ats_axi.v`), simulating it, packaging it as a Vivado IP core, integrating it with the Zynq UltraScale+ MPSoC and AXI DMA on the **AMD Kria KR260** (`xck26-sfvc784-2LV-c`, board `kr260_som`), and deploying the overlay with PYNQ.

Prerequisite: Vivado 2022.1 project targeting `kr260_som` with the 6 core RTL files (`rtl/ats_timer.v`, `rtl/ats_ingress.v`, `rtl/ats_scheduler.v`, `rtl/ats_sync_fifo.v`, `rtl/ats_tx_select.v`, `rtl/ats_top.v`) and `sim/tb_ats_top.v` passing (`ALL CHECKS PASSED`).

Wrapper files (verified in Icarus Verilog and Vivado 2022.1 xsim):

| File | Description | Vivado Role |
|---|---|---|
| `rtl/ats_axi.v` | AXI4-Lite wrapper = IP top level (registers, commands, soft reset, event FIFO, output sink) | **Design source** |
| `sim/tb_ats_axi.v` | Self-checking testbench of the wrapper (models PYNQ software + AXI DMA) | **Simulation source** |

---

## 0. Why not the "Create a new AXI4 peripheral" wizard this time?

What you did before: *Tools → Create and Package New IP → Create a new AXI4 peripheral*.
Vivado generates `myip_v1_0.v` (top) + `myip_v1_0_S00_AXI.v` (AXI-Lite slave with N plain
read/write registers `slv_reg0..N`), and you then edit the template.

That works, but for this design it would cost more than it saves:

| Need | Wizard template | Our wrapper |
|---|---|---|
| Plain R/W registers | yes | yes |
| **Write-only command pulses** (CFG_COMMIT, PACE_START, EV_POP...) | no; you would add pulse logic by hand | built in |
| **Read side effects** (NOW_LO latches NOW_HI) | no | built in |
| **Read-only status from the core** (counters, events) | you must rewrite the read mux | built in |
| **AXI-Stream in + out ports** | the wizard can add AXIS interfaces, but as separate example modules (counters/FIFOs) that you must delete | ports are already there |
| Instantiating `ats_top` + its 6 files | you add them by hand | instantiated |

So the method is: **write the top-level RTL yourself (`ats_axi.v`), simulate it, then use
*Package your current project*** (step C). The result is the same kind of IP as the wizard makes
(a `component.xml` in an `ip_repo` folder), just without the template.

How the wrapper works in one picture:

```
 s_axi (AXI-Lite) --> [write decode] --> CTRL, LINK, CFG_* registers ------------+
                      [CMD write]    --> 1-clock pulses: cfg_we, pace_start,     |
                                         ev_clear, soft reset (16 clocks)        v
 s_axis (from DMA) -----------------------------------------------------> [ ats_top ] --> m_axis (or sink)
                                                                              | ev_valid + ev_* (one per frame)
                                                                              v
                      [read mux]     <-- ID, NOW, counters, STATUS,   [event FIFO 1024 x 403 bit, BRAM]
 s_axi (AXI-Lite) <-- rdata          <-- EV_INFO / EV_* = FIFO head  <-- EV_POP pops it
```

AXI-Lite handshake used (one transaction at a time, which is all PYNQ does):
- **Write**: when AWVALID **and** WVALID are high, AWREADY+WREADY go high for one clock. In that clock
  the register is written (address and data are still valid). Next clock BVALID = 1 until BREADY.
- **Read**: when ARVALID is high, ARREADY goes high for one clock. In that clock the read mux is sampled
  into `rdata`. Next clock RVALID = 1 until RREADY.

---

## Step B: add the wrapper to the project and simulate it (about 20 min)

### B1. Add the files

In Vivado, with `ATS_KR260.xpr` open:

1. *Flow Navigator → Add Sources → **Add or create design sources** → Next → **Add Files*** →
   select `rtl/ats_axi.v`.
   Tick **Copy sources into project** (as you did for the core files) → Finish.
2. *Add Sources → **Add or create simulation sources** → Add Files* →
   `sim/tb_ats_axi.v` → **Copy sources into project** → Finish.
3. *Sources* window → *Hierarchy* tab: `ats_axi` should now contain `u_core : ats_top` (with its 6
   sub-modules) and `u_ev_fifo : ats_sync_fifo`. Right-click **`ats_axi` → Set as Top**.
   (`ats_top` was the top until now; the IP's top must be the wrapper.)
4. *Simulation Sources → sim_1*: right-click **`tb_ats_axi` → Set as Top**.
   Keep `tb_ats_top.v` in sim_1; it is still useful. To run it again later, set it as the top again.

### B2. Run the simulation

1. *Flow Navigator → Run Simulation → Run Behavioral Simulation*.
2. Tcl console: `run all` (once). The test ends at about 1.24 ms simulated time (`$finish`).

Expected console output (trimmed):
```
---------------- T1: ID and reset values ----------------
 ID = 0x41545302
---------------- T2: Phase 1 scenario through AXI-Lite ----------------
 id flow cls  len |  arrival   eligible     held | tx start    tx end | check
  1   0   3  1000 |   100.000    100.000    0.000 |   100.100   108.100 | PASS
  5   1   0  1000 |   132.000    132.000    0.000 |   132.050   140.050 | PASS
  2   0   3  1000 |   108.000    140.000   32.000 |   140.060   148.060 | PASS
  ... (22 rows, in transmission order, all PASS)
 counters: RX 22, TX 20, DROP 2
---------------- T3: SOFT_RESET ----------------
---------------- T4: EV_CLEAR ----------------
---------------- T5: OUT_SINK = 0, frames on m_axis with back-pressure ----------------
 frames seen on m_axis: 3
 ALL WRAPPER CHECKS PASSED
```
The rows come out in **transmission order** (the order of the event FIFO), so frame 5 (class 0)
appears before frame 2, and 17/16/15 show strict priority. The eligibility values are the same
as Phase 1.

What the tests cover:

| Test | Checks |
|---|---|
| T1 | ID register, reset values CTRL = `0x0001020C` (ATS_EN 0xC, OUT_SINK 1, EV_EN 1), LINK = 8 |
| T2 | Flow configuration through registers, PACE_START, event read-out through `EV_*`/`EV_POP`, every eligibility/drop/arrival, RX/TX/DROP counters, EV_LEVEL, EV_LOST |
| T3 | SOFT_RESET clears time and counters; CTRL is kept |
| T4 | EV_CLEAR empties the event FIFO |
| T5 | OUT_SINK = 0: frames really leave on `m_axis` with random back-pressure; payload checked |

Useful waveform signals: `dut/s_axi_*`, `dut/wr_en`, `dut/rd_en`, `dut/cmd_*`, `dut/core_rst_n`,
`dut/ev_push`, `dut/ev_pop`, `dut/ev_level`, `dut/u_core/u_tx_select/ev_valid`.

### B3. Optional: quick out-of-context synthesis (resource check before packaging)

*Run Synthesis* with `ats_axi` as the top. There are no pins, so Vivado may warn about the missing I/O
constraints; that is fine for a utilization check. Expected roughly: 20 BRAM36 for the data FIFOs +
about 12 BRAM36 for the event FIFO, 2-3 DSPs, a few thousand LUTs/FFs.
In *Open Synthesized Design → Report Utilization → Memory*, check that the FIFOs are **Block RAM**
(not LUT as Memory). Before packaging, *Reset Runs* (right-click *synth_1*) so the packager does
not take the stale run along. (Synthesis is your job; this step is optional.)

**Done when (M2):** `ALL WRAPPER CHECKS PASSED`.

---

## Step C: package the IP (about 20 min)

1. Make sure **`ats_axi` is the top** in Design Sources.
2. *Tools → **Create and Package New IP*** → Next → **Package your current project** → Next.
3. *IP location*: `<workspace>/ip_repo` (create the folder if needed). If Vivado asks
   whether to copy the sources into the IP directory, say **yes**, so the IP does not depend on the project folder.
   Finish. A new window *"edit_ip_project"*/*Package IP – ats_axi* opens.
4. **Identification**: Vendor `user.org`, Library `user`, Name `ats_axi`, Version `1.0`,
   Display name `ATS 802.1Qcr`, Description `IEEE 802.1Qcr Asynchronous Traffic Shaper with AXI-Lite control`.
5. **Compatibility**: make sure *Zynq UltraScale+* is listed (add the family if only the current part is shown).
6. **File Groups**: *Synthesis* must list exactly the 7 design files (`ats_axi.v` + 6 core files).
   If `tb_ats_top.v`/`tb_ats_axi.v` appear under *Simulation*, you may remove them (right-click → Remove);
   they do no harm either way.
7. **Customization Parameters**: `C_S_AXI_ADDR_WIDTH` (8) and `EV_DEPTH` (1024) appear. Leave them.
8. **Ports and Interfaces**: you should see these interfaces, created automatically from the port names and
   the `X_INTERFACE_*` attributes in `ats_axi.v`:
   - `s_axi` — *aximm_rtl*, slave (AXI4-Lite)
   - `s_axis` — *axis_rtl*, slave
   - `m_axis` — *axis_rtl*, master
   - `aclk` — clock, with `ASSOCIATED_BUSIF = s_axi:s_axis:m_axis`, `ASSOCIATED_RESET = aresetn`
   - `aresetn` — reset, `POLARITY = ACTIVE_LOW`
   If a bus is missing: right-click the leftover ports → *Auto Infer Interface* → pick the bus type.
   Double-click `aclk` → *Parameters* tab to confirm ASSOCIATED_BUSIF.
9. **Addressing and Memory**: under *Memory Maps* there should be `s_axi` with an address block
   (e.g. `reg0`). Set its **Range = 4096** (4K; the 8-bit address only uses 256 bytes, 4K is the smallest BD range).
   If no memory map exists: right-click → *Add Memory Map* → name `s_axi` → add address block, range 4096.
10. **Review and Package** → *Package IP*. Close the packager window when asked.
11. Check: *Window → IP Catalog* → search `ATS` → **ATS 802.1Qcr** under *User Repository*.

**Later RTL changes:** edit the file in ATS_KR260 → *Tools → Create and Package New IP*... or open the
packager again (*Flow Navigator → Edit Packaged IP*), increase the revision → *Re-Package IP*. Then in the
block-design project: *Reports → Report IP Status → Upgrade Selected*.

**Done when (M3):** "ATS 802.1Qcr" is in the IP Catalog.

---

## Step D: block design and bitstream

Recommended: create a **separate system project** (e.g., `<workspace>/ATS_KR260_BD/ATS_KR260_BD.xpr`) targeting the KR260 board with no RTL sources. This keeps the IP-source project and the system block-design project cleanly decoupled.

1. *Settings → IP → Repository → +* → `<workspace>/ip_repo` → OK
   (Vivado reports "1 IP found").
2. *Create Block Design* → name **`ats_kr260`**.
3. **+** → *Zynq UltraScale+ MPSoC* → green bar **Run Block Automation** → *Apply Board Preset* ✓ → OK.
4. Double-click the PS, in *PS-PL Configuration*:
   - *PS-PL Interfaces → Master Interface*: **AXI HPM0 FPD** ✓; untick AXI HPM1 FPD (and HPM0 LPD if ticked).
   - *PS-PL Interfaces → Slave Interface → AXI HP*: **AXI HP0 FPD** ✓.
   - *General → Interrupts → PL to PS*: **IRQ0[0-7]** ✓.
   - *Clock Configuration → Output Clocks → Low Power Domain Clocks → PL Fabric Clocks*: **PL0 = 100 MHz** ✓, the others off.
   → OK.
5. **+** → *AXI Direct Memory Access* → double-click:
   **Enable Scatter Gather Engine ☐ (off)**, Width of Buffer Length Register **26**, Address Width 32,
   Read channel: Stream Data Width **64**, Max Burst Size 64; Write channel: Stream Data Width **64**, Max Burst Size 64. → OK.
6. **+** → *ATS 802.1Qcr* (`ats_axi_0`).
7. Draw the stream wires by hand:
   `axi_dma_0/M_AXIS_MM2S` → `ats_axi_0/s_axis`, and `ats_axi_0/m_axis` → `axi_dma_0/S_AXIS_S2MM`.
8. **Run Connection Automation** → *All Automation* ✓ → OK. It adds 2 SmartConnects and a `proc_sys_reset`,
   and connects `pl_clk0` / `peripheral_aresetn` everywhere. If it asks for a clock, choose
   `/zynq_ultra_ps_e_0/pl_clk0 (100 MHz)` everywhere.
9. **+** → *Concat* (2 inputs): `axi_dma_0/mm2s_introut` → `In0`, `axi_dma_0/s2mm_introut` → `In1`,
   `dout` → `zynq_ultra_ps_e_0/pl_ps_irq0`.
10. *Address Editor* → *Assign All*. Note the base of `ats_axi_0` (typically `0xA000_0000`).
11. **Validate Design** (F6). Fix errors; warnings about unconnected optional pins are fine.
12. *Sources → right-click `ats_kr260.bd` → Create HDL Wrapper → Let Vivado manage* → **Generate Bitstream**.
    No XDC with pins is needed.
13. After implementation: *Open Implemented Design* → **Report Timing Summary** (WNS ≥ 0, WHS ≥ 0),
    **Report Utilization**, **Report Power**. Save them (text/screenshots) for the report.
14. Collect the overlay (both files must have the **same base name**):
    - `ATS_KR260_BD.runs/impl_1/ats_kr260_wrapper.bit` → copy as `ats.bit`
    - `ATS_KR260_BD.gen/sources_1/bd/ats_kr260/hw_handoff/ats_kr260.hwh` → copy as `ats.hwh`

**Done when (M4):** `ats.bit` + `ats.hwh` exist and timing is met.

---

## Step E: load the overlay on the KR260

Hardware: cable in **J10C**, micro-USB in **J4**, power on.

```bash
# PC
scp ats.bit ats.hwh ubuntu@<board-ip>:~/
# board (SSH from VS Code)
sudo xmutil unloadapp                       # kr260-dp is loaded at every boot
sudo mkdir -p /root/jupyter_notebooks/ats
sudo cp ~/ats.bit ~/ats.hwh /root/jupyter_notebooks/ats/
```
Jupyter (`http://<board-ip>:9090/lab`, password `xilinx`) → new notebook in `ats/`:
```python
from pynq import Overlay
ol  = Overlay('/root/jupyter_notebooks/ats/ats.bit')
ats = ol.ats_axi_0
print(hex(ats.read(0x00)))      # 0x41545302
print(hex(ats.read(0x04)))      # 0x1020c
a = ats.read(0x40); b = ats.read(0x40); print(b - a)   # > 0: the ns timer runs
```
**Done when (M5):** the ID is `0x41545302`.

## Step F: hardware experiments

The wrapper testbench T2 mirrors the exact control sequence used by the Python PYNQ driver (`sw/ats_driver.py`):
`SOFT_RESET → EV_CLEAR → CTRL/LINK → configure flows → wait > CBS/CIR → DMA transfer → PACE_START → read events (EV_INFO, EV_*, EV_POP)`.
- **E1 (`sw/run_e1.py`):** Verified on KR260 (`E1 RESULT: ALL PASS`, `RX=22, TX=20, DROP=2`).
- **E2–E8 (`sw/run_experiments.py`):** All 46 hardware runs passed (`0 golden-model mismatches`); raw CSV/JSON logs are in `results/` and rendered plots are in `docs/figures/`.
- **S2MM End-to-End Check (`sw/run_s2mm.py`):** Verified `OUT_SINK=0` across 64..1504 B frames and shaped/dropped/priority traffic (`S2MM END-TO-END DATAPATH RESULT: ALL PASS`).

---

## Step G (Optional): System ILA hardware waveform capture

Uses the existing **J4 micro-USB cable** (built-in JTAG on the KR260) — no extra Ethernet cables needed:

1. Open your block-design project (`ATS_KR260_BD.xpr`) and open the Block Design (`ats_kr260.bd`).
2. Right-click each of the three interface nets on `ats_axi_0` → **Debug**:
   - `axi_dma_0/M_AXIS_MM2S` → `ats_axi_0/s_axis`
   - `ats_axi_0/m_axis` → `axi_dma_0/S_AXIS_S2MM`
   - `ps8_0_axi_periph/M00_AXI` → `ats_axi_0/s_axi`
3. Click the green bar **Run Connection Automation** → tick all 3 `Debug` interfaces (it automatically inserts one `system_ila_0` connected to `pl_clk0` and `peripheral_aresetn`) → OK.
4. Double-click `system_ila_0` → set **Sample Data Depth = 4096** (or 8192) → OK.
5. **Validate Design** (F6) → **Generate Bitstream**.
6. Copy the new `ats_kr260_wrapper.bit` and `ats_kr260.hwh` to the board as `ats.bit` and `ats.hwh`, plus copy `ATS_KR260_BD.runs/impl_1/ats_kr260_wrapper.ltx` (the debug probes file) to a convenient folder on the PC.
7. In Jupyter on the board, load `Overlay('/root/jupyter_notebooks/ats/ats.bit')` first (so PYNQ programs the bitstream and enables `pl_clk0`).
8. In Vivado on the PC: *Flow Navigator → **Open Hardware Manager** → Open Target → Auto Connect*.
   Select `xck26_0`, set **Probes file** to `ats_kr260_wrapper.ltx`.
9. In the ILA trigger setup:
   - Add trigger on `slot_0 : axi_dma_0_M_AXIS_MM2S : TVALID == 1` (or `slot_1 : ats_axi_0_m_axis : TVALID == 1`), set Trigger Position = `512`.
   - Click **Run Trigger** (`>>`), then run `run_e1.main(ol)` or `run_s2mm.main(ol)` in Jupyter.
   - Save screenshots of the captured `s_axis` / `m_axis` / `s_axi` hardware waveforms for the report.

---

## Register quick reference (`rtl/ats_axi.v`)

| Offset | Name | Notes |
|---|---|---|
| 0x00 | ID | `0x41545302` |
| 0x04 | CTRL | `[3:0]` ATS_EN, `[8]` PACE_EN, `[9]` OUT_SINK, `[16]` EV_EN; reset `0x0001020C` |
| 0x08 | LINK | ns per byte, reset 8 |
| 0x0C | CMD | `1` = CFG_COMMIT, `2` = PACE_START, `4` = EV_CLEAR, `0x80000000` = SOFT_RESET |
| 0x10/0x14/0x18 | CFG_FLOW / CFG_GROUP / CFG_NS_PER_BYTE | |
| 0x20/0x24, 0x28/0x2C | CFG_E2F, CFG_MAXRES (LO/HI) | |
| 0x40/0x44 | NOW (read LO first) | |
| 0x48/0x4C | PACE_T0 | |
| 0x50/0x54/0x58 | RX / TX / DROP count | |
| 0x5C | STATUS | link_busy, ev_empty, ev_full, s_axis_tvalid, s_axis_tready |
| 0x60/0x64 | EV_LEVEL / EV_LOST | |
| 0x80 | EV_INFO | `[0]` valid, `[1]` drop, `[3:2]` class, `[31:16]` len |
| 0x84..0xB0 | EV_HDR0, EV_HDR1, EV_ARRIVAL, EV_ELIG, EV_TXSTART, EV_TXEND (LO/HI) | |
| 0xC0 | EV_POP | any write |
