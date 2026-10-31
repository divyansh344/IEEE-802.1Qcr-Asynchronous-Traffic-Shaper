# The ATS Research Project, Explained from Zero

This document assumes **no prior knowledge**. It starts with *why* the project exists, then builds every concept in order, and only then walks through the Verilog files, the testbench, the five tests and the figures in your report.

All numbers quoted below come from a real run of your testbench in Vivado xsim (2025.2): **22 / 22 checks PASSED**.

---

## Part 1 – The problem we are solving

### 1.1 Ethernet was not built for "on-time" traffic

Ordinary Ethernet is *best effort*: a switch forwards frames as fast as it can, and when many frames want the same output port, they wait in a queue. Nobody guarantees **how long** they wait.

That is fine for web pages, but not for:

| Application | What it needs |
|---|---|
| Car (brake-by-wire, camera, radar) | Control message must arrive within e.g. 100 µs |
| Factory robots | Cyclic commands with bounded latency |
| Aircraft, trains, audio/video studios | Guaranteed bandwidth, no surprise delays |

The IEEE created **TSN – Time-Sensitive Networking** (a family of IEEE 802.1 standards) to give Ethernet **bounded, predictable latency**.

### 1.2 Why latency becomes unpredictable: bursts

Imagine a sender that is *allowed* 100 Mbit/s on average. If it is silent for a while and then fires 20 frames at once at 1 Gbit/s, it has respected its average but has created a **burst**. That burst fills queues in every switch downstream, and *other* flows sitting behind it suffer large delays. Worse, bursts **grow** as they travel through several switches (frames bunch up).

So, to guarantee latency, a switch must:
1. **Limit how bursty each flow can be** (shaping / regulation).
2. **Re-shape at every hop**, so bursts do not accumulate.

### 1.3 Options inside TSN, and why ATS

| Mechanism | Standard | Idea | Drawback |
|---|---|---|---|
| Time-Aware Shaper (TAS) | 802.1Qbv | Gates open/close on a global schedule | Needs **network-wide time synchronisation** (802.1AS) and a precomputed schedule |
| Credit-Based Shaper (CBS shaper) | 802.1Qav | Per-class credit, smooths audio/video | Per class, not per flow; weaker worst-case bounds across many hops |
| **Asynchronous Traffic Shaper (ATS)** | **802.1Qcr** | **Per-flow token bucket, evaluated with timestamps** | Needs per-flow state |

**ATS** is called *asynchronous* because every switch uses **only its own local clock**. No global time sync, no schedule. Each switch re-shapes each flow with a **token bucket**, so bursts can never grow beyond what was configured. That is exactly what your project implements in hardware (Verilog).

---

## Part 2 – Basic vocabulary

| Term | Meaning in this project |
|---|---|
| **Frame** | One Ethernet packet. We only care about its length in bytes (`len`). |
| **Flow (stream)** | All frames from one source application, e.g. "camera 1". Each flow has its **own token bucket**. 4-bit field → **16 flows**. |
| **Traffic class** | Priority level of the output queue (0 = lowest, 3 = highest). 2-bit → **4 classes**. |
| **Ingress / Egress** | Port where a frame enters / leaves the switch. The project models **one egress port**. |
| **Store-and-forward** | Switch first receives the *whole* frame, then forwards it. So the frame's **ArrivalTime = the moment its last bit was received**. |
| **Line rate** | Speed of the egress link, here **1 Gbit/s** → 1 byte takes 8 ns, 1000 B take **8 µs**. |
| **Descriptor** | A small record `{id, flow, class, len, times}` that *stands for* a frame. We move descriptors, not payload bytes. |
| **Eligibility time** | Earliest moment a frame is *allowed* to be transmitted. |
| **Transmission time** | Moment the frame actually starts on the wire (≥ eligibility time, since the link may be busy). |

> [!IMPORTANT]
> "Eligible" ≠ "transmitted". ATS decides **when a frame may go**. A separate block (transmission selection) decides **which eligible frame goes next** on a free link. Test 4 demonstrates this difference.

---

## Part 3 – The token bucket (the heart of ATS)

### 3.1 The analogy

A bucket holds **tokens**; 1 token = permission to send 1 byte.

- Tokens drip in at a constant rate **CIR** (Committed Information Rate), e.g. 100 Mbit/s = **12.5 bytes per µs**.
- The bucket can hold at most **CBS** tokens (Committed Burst Size), e.g. **1500 B**. Extra tokens overflow and are lost.
- A frame of length L may leave only when the bucket holds **≥ L tokens**; it then removes L tokens.

Consequences:
- **Long-term rate ≤ CIR** (tokens cannot arrive faster).
- **Largest burst ≤ CBS** (you can never save more than CBS).

### 3.2 The burst bound (Figure 5)

Over *any* time window of length Δt, a flow leaving a token bucket can send at most

$$\text{bytes}(\Delta t) \le b + r\cdot\Delta t \qquad (b = \text{CBS},\ r = \text{CIR})$$

This straight line is called the **arrival curve** in *network calculus*, the mathematics used to compute worst-case latency in TSN. If every switch guarantees that each flow obeys `b + r·t`, the worst-case delay of the whole network can be calculated. That is why the shaper exists, and why Figure 5 plots exactly this line.

### 3.3 Numbers used in the project (flow 0)

| Quantity | Formula | Value |
|---|---|---|
| CIR | given | 100 Mbit/s = 12.5 B/µs |
| Time to earn 1 byte | 8000 / CIR(Mbit/s) ns | **80 ns** |
| LengthRecoveryDuration for 1000 B | L / CIR | **80 µs** |
| LengthRecoveryDuration for 500 B | | **40 µs** |
| EmptyToFullDuration | CBS / CIR | 1500 × 80 ns = **120 µs** |

Why `8000 / Mbps`? 1 byte = 8 bits. At R Mbit/s one bit lasts 1000/R ns, so one byte lasts 8 × 1000/R = **8000/R ns**. This is the function [`bytes_to_ns`](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_scheduler.v#L92-L99).

---

## Part 4 – How 802.1Qcr implements the bucket **without counting tokens**

### 4.1 Why not just keep a token counter?

A naïve design adds tokens every clock cycle for every flow and subtracts on each frame. With many flows that means many adders running all the time, plus rounding problems for fractional tokens per cycle.

802.1Qcr uses a smarter idea: **store one timestamp per flow** and compute everything **only when a frame arrives**.

### 4.2 The single state variable: `BucketEmptyTime`

> **BucketEmptyTime (BET)** = the time at which the bucket was (or will be) empty.

From it, the token count at any time t follows directly:

$$\text{tokens}(t) = \min\big(\text{CBS},\ (t - \text{BET})\cdot \text{CIR}\big)$$

The bucket is **full** at `BucketFullTime = BET + CBS/CIR`.

### 4.3 The algorithm (per arriving frame, length L, arrival t)

```text
LengthRecoveryDuration   = L   / CIR
EmptyToFullDuration      = CBS / CIR
SchedulerEligibilityTime = BET + LengthRecoveryDuration     // when L tokens exist
BucketFullTime           = BET + EmptyToFullDuration
EligibilityTime          = max(t, GroupEligibilityTime[g], SchedulerEligibilityTime)

if (EligibilityTime - t <= MaxResidenceTime):               // accept
    GroupEligibilityTime[g] = EligibilityTime
    if EligibilityTime < BucketFullTime:
        BET = SchedulerEligibilityTime
    else:
        BET = SchedulerEligibilityTime + (EligibilityTime - BucketFullTime)
else:
    discard frame (state unchanged)
```

### 4.4 Where these formulas come from (derivation)

1. **When do L tokens exist?** Solve `(t − BET)·CIR = L` → `t = BET + L/CIR` = **SchedulerEligibilityTime**.
2. **Why max with arrival t?** A frame cannot leave before it arrived.
3. **Why max with GroupEligibilityTime?** See 4.5.
4. **Updating BET.** After the frame leaves at time E, the remaining tokens are `tokens(E) − L`. The new BET is the time at which a bucket with that many tokens "was empty": `E − (tokens(E) − L)/CIR`.
   - **Bucket not capped** (E < BucketFullTime): tokens(E) = (E − BET)·CIR → new BET = BET + L/CIR = **SchedulerEligibilityTime**.
   - **Bucket capped at CBS** (E ≥ BucketFullTime): tokens(E) = CBS → new BET = E − CBS/CIR + L/CIR = **SchedulerEligibilityTime + (E − BucketFullTime)**.

   The second case accounts for tokens that *overflowed* while the bucket was full – they are lost, so BET moves forward.

### 4.5 Scheduler groups (interleaved regulator)

A real switch cannot afford one queue per flow. ATS lets several flows share **one FIFO queue** (a "scheduler group" / *interleaved regulator*). In a FIFO, a frame cannot leave before the frame in front of it. So the standard forces:

> A frame's eligibility time is never earlier than that of the previous frame of its group.

That is `GroupEligibilityTime[g]`. It keeps the computed times consistent with FIFO order. Test 2 shows a frame whose own bucket is full but which still waits because of its group.

### 4.6 MaxResidenceTime

If a frame would be held longer than `MaxResidenceTime`, it is **discarded**. Reason: a frame that arrives far too late (e.g. because of a faulty or misbehaving sender) would otherwise occupy buffers and break the latency guarantee for everyone. The discarded frame **does not consume tokens and does not change group state** (Test 3 checks this).

### 4.7 "Reserving" tokens at arrival

All of this is computed **at arrival**, even if the eligibility time is in the future. The tokens are effectively *reserved* in advance by moving BET forward. That is why the testbench log prints negative token counts, e.g. frame 3: `tokens -300 B`. Negative means: "those tokens are already promised to earlier frames still waiting".

---

## Part 5 – Hardware architecture

### 5.1 Block diagram

```mermaid
flowchart LR
    TB["Testbench: in_valid, id, flow, class, len"] --> ING["ats_ingress: stamps ArrivalTime"]
    TMR["ats_timer: now_ns"] --> ING
    TMR --> SCH
    TMR --> TX
    ING --> SCH["ats_scheduler: 802.1Qcr computation, drop decision"]
    SCH -->|"accepted, by class"| Q0["FIFO class 0"]
    SCH --> Q1["FIFO class 1"]
    SCH --> Q2["FIFO class 2"]
    SCH --> Q3["FIFO class 3"]
    Q0 --> TX["ats_tx_select: strict priority + 1 Gbit/s link model"]
    Q1 --> TX
    Q2 --> TX
    Q3 --> TX
    TX --> OUT["tx_valid, tx_start_ns, tx_end_ns"]
```

### 5.2 Why this split?

It mirrors the real data path of a TSN switch port: **receive → classify/shape → queue → select → transmit**. Each block has one job, so each can be understood, tested and later replaced (e.g. a synthesizable scheduler) independently.

### 5.3 Module-by-module

#### a) [ats_timer.v](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_timer.v) – the local clock
- A 64-bit counter `now_ns`, +1 ns per clock (`CLK_PERIOD_NS = 1`).
- **Why local?** ATS needs no global time – this *is* the "asynchronous" in ATS.
- **Why 64 bits?** 2⁶⁴ ns ≈ 584 years: it never wraps, so no wrap-around comparison logic is needed.
- **Why ns?** All 802.1Qcr quantities are durations; one common unit makes every comparison a simple `>=`.

#### b) [ats_ingress.v](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_ingress.v) – ingress port
- `in_valid` pulses for one clock when the **last bit** of a frame has been received (store-and-forward).
- It registers the descriptor and stamps `req_arrival <= now_ns`. That is the frame's **ArrivalTime** as defined by the standard.
- **Why descriptors only?** Shaping depends only on flow, class, length and time – never on the payload. Moving 1500 bytes of data would add complexity and nothing to the research question.

#### c) [ats_scheduler.v](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_scheduler.v) – the ATS algorithm
Storage:
- Per flow: `cir_mbps`, `cbs_bytes`, `max_res`, `group_of` (configuration) and `bucket_empty` (state = BET).
- Per group: `group_elig` (GroupEligibilityTime). 3-bit → 8 groups.

Computation ([lines 102-120](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_scheduler.v#L102-L120)) is a line-by-line copy of Part 4.3: `sched_elig`, `bucket_full`, two-step `max`, `too_late`, `new_bet`.

Key design decisions:
| Decision | Why |
|---|---|
| Times are **signed** | On configuration the bucket must start **full**. That means `BET = now − CBS/CIR`, which is negative right after reset (≈ −120 µs). Signed arithmetic handles it naturally. |
| Bucket starts full | Realistic: a flow that has never sent has saved up its full burst. |
| `cfg_ats_en` per class (here `4'b1100`) | Only classes 3 and 2 are shaped; 1 and 0 are ordinary best-effort traffic → eligible immediately. Shows ATS coexisting with normal traffic. |
| CIR = 0 → not shaped | Unconfigured flows must not hang forever (`bytes_to_ns` returns 0). |
| Unconfigured `max_res = T_INF` | Never dropped. |
| On drop, **no state update** | Required by the standard; a discarded frame used no tokens. |
| Whole computation in **one clock** | Phase 1 is about correctness, not timing closure. |
| Extra debug outputs `res_bucket_empty`, `res_sched_elig`, `res_group_elig` | Let the testbench print *why* each decision was made. |

#### d) [ats_sync_fifo.v](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_sync_fifo.v) – one queue per class
- Stores descriptors `{id, flow, len, arrival, elig}` (depth 32).
- **First-word-fall-through**: the oldest entry is always visible on `dout`, so transmission selection can look at the head's eligibility time without first issuing a read.
- Pointers have **one extra bit** (`[AW:0]`). `count = wr_ptr − rd_ptr` then distinguishes *full* (count = DEPTH) from *empty* (count = 0) – a classic FIFO trick.
- **Why one queue per class (not per flow)?** That is how real switches are built (802.1Q has up to 8 class queues). Flows of a class share the queue.

#### e) [ats_tx_select.v](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_tx_select.v) – transmission selection + link
- **Ready**: a class is ready when its queue is non-empty **and** `now_ns >= head.elig` ([line 58](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_tx_select.v#L58)). Because `elig` is placed in the lowest bits of the descriptor, `q_head[c*QW +: TS_W]` *is* the eligibility time.
- **Strict priority**: the loop goes 0→3 and later (higher) ready classes overwrite `win`, so the **highest ready class wins**.
- **FIFO order** inside a class: frames behind the head wait even if eligible (head-of-line). Consistent with group eligibility (4.5).
- **Link model**: when a frame starts, the link is busy for `len × 8000 / LINK_MBPS` ns (1000 B → 8 µs). `busy_until` stores the end time.
- **Non-pre-emptive**: a frame on the wire is never interrupted (no 802.1Qbu frame pre-emption in this model).
- `tx_valid` pulses once per frame with `tx_start_ns` and `tx_end_ns`, so latency = `tx_end − arrival` can be measured.

#### f) [ats_top.v](file:///D:/Vivado_Files/Research_Project/Research_Project.srcs/sources_1/imports/Desktop/ats_top.v) – wiring + statistics
- Instantiates everything; a `generate` loop builds the 4 class FIFOs.
- A FIFO is written only if `res_valid && !res_drop && res_class == c`.
- Counters: `drop_count` (MaxResidenceTime), `overflow_count` (queue full), `tx_count`.

### 5.4 Cycle-level path of one frame (why you see "+3 ns")

| Clock edge | What happens |
|---|---|
| 0 | Testbench raised `in_valid` (when `now_ns = t`) |
| 1 | `ats_ingress` registers it, `req_arrival = t` |
| 2 | `ats_scheduler` computes and registers `res_elig` |
| 3 | Descriptor is written into the class FIFO |
| 3 (same cycle it becomes visible) | `ats_tx_select` sees a ready head, link free → starts at `t + 3 ns` |

That is why frames eligible *at arrival* start at e.g. **100.003 µs**, while frames held in the queue (frame 3 at **220.000 µs**) start exactly on time – they were already waiting. The testbench allows this with `PROC_DELAY_NS = 3`.

---

## Part 6 – The testbench ([tb_ats_top.v](file:///d:/Vivado_Files/Research_Project/Research_Project.srcs/sim_1/imports/Desktop/tb_ats_top.v))

| Feature | Why it is done that way |
|---|---|
| **1 GHz clock** (1 tick = 1 ns) | Every timestamp is an exact integer number of ns → expected values can be computed by hand with no rounding. |
| **Stimulus on the falling edge** | DUT samples on the rising edge; changing inputs half a cycle earlier avoids simulation race conditions. |
| `frame_at(t, id, flow, class, len)` | Injects a frame at a precise ArrivalTime, so each scenario is deterministic. |
| `expect_tx` / `expect_drop` | Hand-computed expected eligibility time and start time → **self-checking**: no need to inspect waveforms. |
| Monitors peek into `dut.u_scheduler` | Print tokens and the three `max()` terms for every decision – the log explains itself. |
| Final table + `ats_results.csv` | PASS/FAIL per frame and data for plots (your report figures). |
| Flows 1, 9, 10 not configured | They use classes 0/1, which are not shaped anyway. |

Configuration ([line 303](file:///d:/Vivado_Files/Research_Project/Research_Project.srcs/sim_1/imports/Desktop/tb_ats_top.v#L303-L307)):

| Flow | CIR | CBS | MaxResidenceTime | Group | Used in |
|---|---|---|---|---|---|
| 0 | 100 Mbit/s | 1500 B | 1 ms | 0 | Tests 1, 5 |
| 4 | 100 | 1500 | 1 ms | 2 | Test 2 |
| 5 | 100 | 1500 | 1 ms | 2 | Test 2 |
| 7 | 100 | 1500 | **50 µs** | 4 | Test 3 |
| 8 | 200 | 1500 | 1 ms | 5 | Test 4 |

Each test uses different flows/groups and is separated in time, so tests never influence each other.

---

## Part 7 – The five tests and what each one proves

### Test 1 – Token bucket shaping (→ Figure 4)
Flow 0 sends four 1000 B frames back-to-back (8 µs apart = line rate), plus one class-0 frame.

| Frame | Arrival | Tokens at arrival | Eligible | TX start | Explanation |
|---|---|---|---|---|---|
| 1 | 100 | 1500 | **100** | 100.003 | Full bucket, goes at once, 500 B left |
| 2 | 108 | 600 | **140** | 140.003 | Needs 400 B more = 32 µs |
| 3 | 116 | −300 | **220** | 220.000 | Bucket empty at 140, +80 µs |
| 4 | 124 | −1200 | **300** | 300.000 | +80 µs |
| 5 (class 0) | 132 | – | **132** | 132.003 | Not shaped, overtakes 3 and 4 |

**Proves:** CBS burst allowance, CIR spacing (80 µs per 1000 B), and that shaping one flow does not block other classes. Frame 2 starts at 140.003 because frame 5 occupied the link until 140.003.

### Test 2 – Scheduler group
| Frame | Flow | Arrival | Eligible | TX start |
|---|---|---|---|---|
| 6 | 4 | 400 | 400 | 400.003 |
| 7 | 4 | 408 | 440 | 440.000 |
| 8 | 5 | 416 | **440** | 448.000 |

Frame 8's *own* bucket is full (it could go at 416), but group 2's GroupEligibilityTime is 440 → it must wait. It then starts at 448 because frame 7 is on the link until then. **Proves:** interleaved-regulator FIFO ordering, and eligible ≠ transmitted.

### Test 3 – MaxResidenceTime = 50 µs
| Frame | Arrival | Would be eligible | Held | Result |
|---|---|---|---|---|
| 9 | 600 | 600 | 0 | sent |
| 10 | 608 | 640 | 32 µs | sent |
| 11 | 616 | 720 | 104 µs | **dropped** |
| 12 | 624 | 720 | 96 µs | **dropped** |
| 13 | 700 | 720 | 20 µs | sent |

Frame 13 gets 720 µs – the same as if 11 and 12 never existed. **Proves:** discard works and dropped frames consume no tokens.

### Test 4 – Strict priority on a busy link
| Frame | Class | Arrival | TX start |
|---|---|---|---|
| 14 | 0 | 800 | 800.003 (link free) |
| 15 | 0 | 802 | 832.003 (last) |
| 16 | 1 | 804 | 824.003 |
| 17 | 3 (ATS) | 806 | **812.003** (first after 14) |

All are eligible immediately, but at 812 µs the highest class wins: 17 → 16 → 15. Frame 17 still had to wait for frame 14 (no pre-emption). **Proves:** strict-priority selection and non-pre-emptive link.

### Test 5 – Burst after idle (→ Figure 5)
Flow 0 has been idle since 300 µs → bucket full again. Five 500 B frames, 4 µs apart.

| Frame | Arrival | Tokens | Eligible |
|---|---|---|---|
| 18 | 1000 | 1500 | 1000 |
| 19 | 1004 | 1050 | 1004 |
| 20 | 1008 | 600 | 1008 |
| 21 | 1012 | 150 | **1040** |
| 22 | 1016 | −300 | **1080** |

**Proves:** the bucket refills only up to CBS (3 × 500 B pass at line rate), then frames are spaced at CIR (500 B per 40 µs).

---

## Part 8 – The figures in your report

### Figure 4 – Token level of flow 0 (Test 1)
- x-axis: time; y-axis: tokens in the bucket.
- Each **rising ramp** has slope 12.5 B/µs (CIR).
- Each **vertical drop** is a frame becoming eligible and taking 1000 B.
- Dots on the 1000 B line: frames 2, 3, 4 become eligible exactly when 1000 tokens exist.
- After 300 µs the bucket refills and **saturates at 1500 B at 420 µs** (300 + 120): the CBS cap.
- Note: the plot draws tokens as consumed at eligibility time; the hardware reserves them at arrival (negative tokens in the log). Both give identical eligibility times.

### Figure 5 – Cumulative bytes vs bound (Test 5)
- **Orange (offered)**: what the sender pushed – 2500 B by 1016 µs. It crosses above the bound.
- **Blue (released)**: what the shaper let through.
- **Dashed**: `1500 + 12.5·(t − 1000)` – the token-bucket arrival curve (Part 3.2).
- Blue never exceeds the dashed line and touches it at 1040 and 1080 µs → the shaper is **exactly** as permissive as allowed, never more. This is the guarantee downstream switches rely on for latency calculation.
- <!-- update contributor list -->

---

## Part 9 – Phase 1 simplifications (what is *not* hardware-ready yet)

The code says it is a **behavioural model for learning in simulation**. Things to change for an FPGA implementation:

| Simplification | Why it is OK now | What to do for synthesis |
|---|---|---|
| Division `/` with arbitrary CIR | Exact and readable | Precompute ns-per-byte (or 1/CIR) at configuration time → multiply only |
| Entire algorithm in one clock | Correctness first | Pipeline over several cycles |
| 64-bit times everywhere | No wrap-around thinking | Narrower timestamps with modular comparison |
| Per-flow arrays in registers | Simple | Block RAM; read-modify-write pipeline |
| Descriptors only, no payload | Shaping ignores payload | Add packet buffer + descriptor pointers |
| 1 GHz, 1 ns tick | Exact hand calculations | Real clock (e.g. 125–250 MHz) with `CLK_PERIOD_NS` > 1 |
| No frame pre-emption, one egress port | Keeps focus on ATS | Extend if needed |

A subtle point to remember: an **unconfigured flow** (CIR = 0) in an **ATS class** would be "not shaped" but would still update group 0's GroupEligibilityTime. It never happens in your tests (unconfigured flows use classes 0/1), but it is worth mentioning as a limitation.

---

## Part 10 – End-to-end summary in one paragraph

A frame finishes arriving → **ingress** stamps its ArrivalTime using the switch's **local** nanosecond clock → the **scheduler** looks up the frame's flow, and from a single stored timestamp (BucketEmptyTime) computes when the flow's token bucket will hold enough tokens, takes the maximum with the arrival time and the group's last eligibility time, and either **discards** the frame (would wait longer than MaxResidenceTime) or records its **EligibilityTime** and updates the flow and group state → the descriptor is put into its **class FIFO** → **transmission selection** sends, whenever the 1 Gbit/s link is free, the head frame of the **highest-priority class whose eligibility time has passed**. The result: every shaped flow leaves the switch obeying `CBS + CIR·t`, so bursts never grow and worst-case latency can be calculated – which is the whole purpose of IEEE 802.1Qcr ATS.

---

## Glossary

| Term | Short definition |
|---|---|
| TSN | Time-Sensitive Networking, IEEE 802.1 standards for deterministic Ethernet |
| ATS | Asynchronous Traffic Shaper, IEEE 802.1Qcr |
| CIR | Committed Information Rate – token refill rate |
| CBS | Committed Burst Size – bucket capacity |
| BucketEmptyTime | Time at which the bucket was / will be empty (the only per-flow state) |
| SchedulerEligibilityTime | When the bucket holds enough tokens for this frame |
| GroupEligibilityTime | Last eligibility time given in a scheduler group (FIFO consistency) |
| MaxResidenceTime | Max allowed holding time; beyond it, discard |
| Interleaved regulator | Several flows shaped in one shared FIFO |
| Arrival curve | Upper bound `b + r·t` on traffic in any window (network calculus) |
| Strict priority | Highest ready class always transmits first |
| FWFT FIFO | First-word-fall-through: head always visible without a read |
| Store-and-forward | Frame fully received before processing |
