# sw/ : board software for the ATS overlay (Step F)

| File | Where | What |
|---|---|---|
| `ats_driver.py` | board | register access, flow configuration, frame builder, `ATS.run()` (one experiment), event read-out |
| `run_e1.py` | board | E1: Phase 1 scenario (22 frames), compared with the simulation |
| `run_s2mm.py` | board | Plan 9.6: end-to-end S2MM payload integrity (`OUT_SINK=0`), shaping, drop & priority order check |
| `ats_golden.py` | board + PC | golden model (same integer arithmetic as the RTL) and all result checks (`analyze`) |
| `ats_exp.py` | board | experiments E2..E8; every run is checked with `analyze`, CSV + `<tag>_summary.json` |
| `run_experiments.py` | board | runner: `main(ol, ['E2','E3'])` or `python3 run_experiments.py E4` |
| `plot_results.py` | PC | figures (PNG + PDF) from the `results/` folder |
| `mock_ats.py`, `test_offline.py` | PC | offline self-test of the scripts and of the checker (no board; numbers are not results) |

## On the board
Copy `ats_driver.py ats_golden.py ats_exp.py run_experiments.py` (and `run_e1.py`) to
`/root/jupyter_notebooks/ats/` (next to `ats.bit`/`ats.hwh`). In a notebook:

```python
from pynq import Overlay
import run_experiments
ol = Overlay('/root/jupyter_notebooks/ats/ats.bit')
res = run_experiments.main(ol, ['E2'])            # start with one, then ['E3','E4','E5','E6','E7','E8']
```
Each experiment prints one line per run (`CHECK PASS` = golden model, eligibility/drop exact, tx start >=
eligibility, FIFO order per class, strict priority, link model, MaxResidenceTime, counters, EV_LOST = 0).

## Then on the PC
```bash
scp -r ubuntu@<board-ip>:/root/jupyter_notebooks/ats/results results/
python3 sw/plot_results.py results docs/figures
```

## What each experiment shows (full measured tables in [`docs/PHASE2_RESULTS_AND_STATS.md`](../docs/PHASE2_RESULTS_AND_STATS.md))
| # | Setup | Result to report |
|---|---|---|
| E2 | flow 0, CIR 100 Mbit/s, 50 x 1000 B burst, CBS 1500/3000 | cumulative eligible bytes <= CBS + CIR*t, 80 us spacing |
| E3 | CIR 50/100/200/500 x CBS 1500/3000/6000 | measured rate = CIR (< 0.1 %), burst = floor(CBS/1000)*1000 B |
| E4 | random 90 & 150 Mbit/s offered on CIR 100, MaxRes 20..500 us | drop ratio vs MaxRes, max held <= MaxRes |
| E5 | 4 flows (2 classes), 1 group / mixed / separate groups | one group = no overtaking in eligibility time |
| E6 | class 3 + 2 ATS (shaped) + class 1 + 0 best effort, ~750 Mbit/s on the 1 G link | wait after eligible per class (strict priority), best effort not shaped |
| E7 | 4 x 1000 random frames, random flow config | 100 % match with the golden model |
| E8 | LINK = 0, no pacer, back-to-back frames 64..1500 B, class 0 and class 3 | pipeline delay (50/100 ns), core throughput (up to 6.32 Gbit/s) |

## Limits (plan 9.5)
* At most 1000 frames per run (event FIFO 1024); the events are read after the run.
* A class FIFO holds 16 KB. If a class backlog gets bigger, the ingress is stalled and arrivals are later than
  planned (`max |arrival - plan|` in the run line). The golden check uses the *measured* arrival times, so it
  stays exact. Keep the plan accurate if you need exact arrival times.
* The pacer release time is 32 bit ns (max ~4.29 s after PACE_START).
* The golden start state assumes the first frame of a flow is not longer than its CBS (a warning is printed otherwise).

