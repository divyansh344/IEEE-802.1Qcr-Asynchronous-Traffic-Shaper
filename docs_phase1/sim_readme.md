# IEEE 802.1Qcr Asynchronous Traffic Shaper (ATS) — Research & Architecture Guide

This README documents the design, architecture, mathematics, and simulation test cases of the **IEEE 802.1Qcr Asynchronous Traffic Shaper (ATS)** Verilog implementation in this repository.

---

## 1. High-Level Architecture Overview

The system models an egress port of a Time-Sensitive Networking (TSN) bridge implementing **Asynchronous Traffic Shaping (IEEE 802.1Qcr)**.

```text
Incoming Descriptors (in_valid, in_id, in_flow, in_class, in_len)
       |
       v
[ ats_ingress ]  ---> Stamps ArrivalTime = now_ns (Store-and-forward)
       |
       v
[ ats_scheduler ] ---> 802.1Qcr Token Bucket + Scheduler Group + Drop Logic
       |               Calculates EligibilityTime: MAX(arrival, group_elig, sched_elig)
       v
[ ats_sync_fifo ] ---> 4 Physical Class FIFOs (Class 0, 1, 2, 3)
       |               Holds descriptors waiting for their eligibility timestamp
       v
[ ats_tx_select ] ---> Strict Priority Selection + 1 Gbit/s Non-Preemptive Link
       |
       v
Egress Wire (tx_valid, tx_start_ns, tx_end_ns)
```

### Module Summary
| Module | File | Purpose |
|---|---|---|
| **Timer** | `ats_timer.v` | 64-bit local nanosecond clock counter (`now_ns`). No network-wide time sync needed. |
| **Ingress** | `ats_ingress.v` | Latches incoming descriptors and stamps arrival time upon last bit arrival. |
| **Scheduler** | `ats_scheduler.v` | Computes eligibility times using `BucketEmptyTime` and `GroupEligibilityTime`. |
| **Queues** | `ats_sync_fifo.v` | FWFT (First-Word-Fall-Through) FIFOs (depth 32), one per traffic class. |
| **Tx Selector** | `ats_tx_select.v` | Strict priority scheduler; models busy time on a 1 Gbit/s physical wire. |
| **Top** | `ats_top.v` | Connects modules and maintains statistics (`tx_count`, `drop_count`, `overflow_count`). |
| **Testbench** | `tb_ats_top.v` | Self-checking testbench covering 5 deterministic test scenarios (22 frames). |

---

## 2. Key Concepts & Architecture Q&A

### 2.1 Descriptors vs. Payloads
* **In this Phase 1 RTL:** The switch operates purely on **frame descriptors** (`{id, flow, len, arrival, elig}`). Actual 1500-byte payload data is not modeled because shaping logic depends strictly on length, arrival time, flow, and class.
* **In a physical switch:** The 1500 bytes sit stationary in a central **Packet RAM Buffer**, while only the compact descriptor travels through the ATS queues.

### 2.2 Flows vs. Groups vs. Classes
* **Flow (`req_flow`, 4-bit, 16 flows):** Represents a specific source application or sensor stream. Each flow has its own independent token bucket registers (`BucketEmptyTime`, `CIR`, `CBS`).
* **Traffic Class (`req_class`, 2-bit, 4 classes):** Represents output transmission priority. Mapped directly to 4 physical FIFO queues. Class 3 is highest priority; Class 0 is lowest.
* **Scheduler Group (`req_group`, 3-bit, 8 groups):** A logical timestamp register (`group_elig[g]`) that tracks the eligibility time of the previous frame in that group to preserve FIFO ordering and prevent head-of-line blocking.

### 2.3 Why 8 Groups and 4 FIFOs?
* **Physical FIFOs are expensive** (RAM, pointers, flags), while **Groups are cheap** (a single 64-bit register).
* IEEE 802.1Q defines 8 priority classes (3-bit PCP). The scheduler was parameterized with `GROUP_W = 3` (8 groups) for standard compliance and future expansion.
* In the testbench, separate group IDs (0, 2, 4, 5) were used to give each test a pristine, isolated register without pulsing a global reset between tests.

---

## 3. The Mathematics of 802.1Qcr Token Bucket

Instead of adding tokens every clock cycle, ATS tracks a single timestamp per flow: **`BucketEmptyTime` (BET)** — the time at which the bucket was (or will be) completely empty.

$$\text{Tokens}(t) = \min\big(\text{CBS},\ (t - \text{BET}) \cdot \text{CIR}\big)$$

### 3.1 Eligibility Time Computation
When a frame of length $L$ arrives at time $T_{\text{arr}}$:
1. $\text{LengthRecoveryDuration} = (L \times 8000) / \text{CIR}$ (ns to earn $L$ bytes)
2. $\text{EmptyToFullDuration} = (\text{CBS} \times 8000) / \text{CIR}$ (ns to fill empty bucket)
3. $\text{SchedulerEligibilityTime} = \text{BET} + \text{LengthRecoveryDuration}$
4. $\text{BucketFullTime} = \text{BET} + \text{EmptyToFullDuration}$
5. $\text{EligibilityTime} = \max(T_{\text{arr}},\ T_{\text{GroupEligibility}},\ \text{SchedulerEligibilityTime})$

### 3.2 Updating BucketEmptyTime (BET)
* **Continuous traffic (Bucket not capped, $E < \text{BucketFullTime}$):**
  $$\text{New BET} = \text{SchedulerEligibilityTime}$$
* **Idle flow (Bucket reached capacity and spilled excess tokens, $E \ge \text{BucketFullTime}$):**
  $$\text{New BET} = \text{SchedulerEligibilityTime} + (E - \text{BucketFullTime})$$
* **Bootup / Reset (`cfg_we = 1`):**
  $$\text{BET} = \text{now} - \text{EmptyToFullDuration} \quad \text{(starts with full bucket)}$$
* **Dropped Frame (`too_late = 1`):**
  $$\text{New BET} = \text{Old BET} \quad \text{(frozen; no tokens consumed)}$$

---

## 4. The Burst Bound & Network Calculus

Over any time window of duration $\Delta t$, an ATS-regulated flow can transmit at most:

$$\text{Bytes}(\Delta t) \le \text{CBS} + \text{CIR} \cdot \Delta t$$

* **$\text{CBS}$ (1500 B):** Allowed initial burst at full link speed (1 Gbit/s).
* **$\text{CIR}$ (12.5 B/µs = 100 Mbit/s):** Maximum sustained rate.
* **Why it matters:** Enforcing this affine arrival curve at every bridge prevents burst amplification across hops, allowing engineers to mathematically prove worst-case end-to-end latency in automotive and aerospace networks.
* **Figure 5 (LaTeX report):** Plots Offered Traffic vs. Bound vs. Released Traffic for Test 5. The released traffic touches the bound line at 1040 µs (2000 B) and 1080 µs (2500 B) without ever crossing it.

---

## 5. Summary of Simulation Test Cases (tb_ats_top.v)

All 22 checks pass in Vivado xsim:

| Test | Topic | Flow & Settings | Observed Behavior & Proven Concept | Result |
|:---:|---|---|---|:---:|
| **1** | Token Bucket Shaping | Flow 0 (100 Mbps, CBS 1500 B, Class 3) | 4 back-to-back 1000 B frames. Frame 1 leaves at 100 µs; Frame 2 held to 140 µs; Frames 3 & 4 spaced by 80 µs. Unshaped Class 0 Frame 5 overtakes waiting frames at 132 µs. | **PASS** |
| **2** | Scheduler Groups | Flows 4 & 5 (100 Mbps, Group 2, Class 2) | Flow 4 Frame 7 delayed to 440 µs. Flow 5 Frame 8 has full tokens but is clamped to 440 µs because of Group 2. Proves FIFO order preservation. | **PASS** |
| **3** | MaxResidenceTime Drop | Flow 7 (100 Mbps, MaxRes = 50 µs, Class 3) | Frames 11 & 12 exceed 50 µs wait (104 µs and 96 µs) and are **dropped**. Frame 13 waits 20 µs and passes at 720 µs, proving dropped frames consumed no tokens. | **PASS** |
| **4** | Strict Priority on Busy Link | Frames 14–17 (Classes 0, 1, 3 on 1 Gbps link) | 1500 B Frame 14 transmits 800–812 µs. Frames 15, 16, 17 queue up. Link frees at 812 µs: Class 3 (17) transmits first, then Class 1 (16), then Class 0 (15). Proves strict priority and non-preemption. | **PASS** |
| **5** | Burst Bound Verification | Flow 0 after idle (CBS = 1500 B) | 5 back-to-back 500 B frames. Frames 18–20 (1500 B) pass at wire speed. Frames 21 & 22 delayed to 1040 µs and 1080 µs (40 µs spacing = 500 B / CIR). Released bytes strictly conform to `CBS + CIR * t`. | **PASS** |

---

## 6. Implementation Notes & Physical Realism

* **1 GHz Simulation Clock:** Chosen for Phase 1 so that `1 clock tick = 1 nanosecond`, enabling direct integer hand calculation of timestamps with zero rounding error.
* **FPGA Synthesis (Phase 2):** Physical FPGAs cannot close single-cycle divider timing at 1 GHz. A synthesizable design will run at **125 MHz** with an 8-bit bus ($8 \text{ bits} \times 125 \text{ MHz} = 1 \text{ Gbit/s}$) and a pipelined scheduler.
* **Unshaped Traffic:** Classes with `cfg_ats_en[class] == 0` completely bypass the scheduler math and are assigned `res_elig = req_arrival` immediately.
* **Frame Discards:** Executed in hardware by disabling the FIFO write enable gate (`wr_en = res_valid && !res_drop && (res_class == c)`). The descriptor is never written to memory, and `drop_count` increments. No Layer-2 retransmissions are attempted.
