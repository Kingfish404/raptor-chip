---
title: Performance Evaluation
permalink: /performance.html
---

# Current Performance Evaluation

Each table identifies its evaluation engine and revision. The RTL simulation
results include `cf58640f3`, and the six-preset gem5 O3 sweep uses `046c95621`.
For the current implementation, see the [core overview](./README.md).
Earlier measurements are in [Performance iterations](./perf-iterations.md).

## Target Presets & Evaluation Setup

All `default*` presets target RV64GC(V) with a 16-entry SQ, 2-cycle pipelined
MUL, 1 FPU pipe, decoupled Load/Store AGU, 16-entry RAS (4 in `default-l2`),
32-entry ITT, 32-entry loop predictor, L1I hit-under-prefetch + 8-entry FDIP,
and degree-2 16-entry L1D IP-stride prefetcher (`rapt_l1d_stride_pf`):

| Preset | Width (F/D/R/C) | ALU Ports | ROB / PRF | ALQ / BRQ / IOQ | BTB | L2 TLB | L1I | L1D (MSHRs) | L2 |
|---|---|---:|---|---|---:|---:|---|---|---|
| `default` | 2 / 2 / 2 / 2 | 2 | 32 / 64 | 8 / 8 / 8 | 512 (4w) | 512 (4w) | 16 KiB, 4w | 16 KiB, 4w (4) | None |
| `default-w3` | 3 / 3 / 3 / 3 | 2 | 64 / 96 | 12 / 12 / 16 | 512 (4w) | 1024 (4w) | 16 KiB, 4w | 16 KiB, 4w (4) | None |
| `default-w4` | 4 / 4 / 4 / 4 | 3 | 64 / 96 | 16 / 12 / 16 | 512 (4w) | 1024 (4w) | 16 KiB, 4w | 16 KiB, 4w (8) | None |
| `default-cache` | 2 / 2 / 2 / 2 | 2 | 32 / 64 | 8 / 8 / 8 | 128 (2w) | 256 (1w) | 128 KiB, 2w | 128 KiB, 32w (4) | None |
| `default-w4-cache` | 4 / 4 / 4 / 4 | 2 | 32 / 64 | 12 / 12 / 16 | 512 (4w) | 1024 (4w) | 128 KiB, 2w | 128 KiB, 32w (4) | None |
| `default-l2` | 2 / 2 / 2 / 2 | 2 | 32 / 64 | 8 / 8 / 8 | 128 (2w) | 256 (1w) | 16 KiB, 4w | 16 KiB, 4w (4) | 512 KiB, 8w |

- **Evaluation engines**:
  1. **gem5 25.1 O3 SE** (`sim/gsim/raptor_se.py --rtl-execution-resources`,
     `1 GHz`, flat `30 ns` backing memory, aligned L1I `TaggedPrefetcher` +
     L1D `StridePrefetcher`; `50M` instructions/benchmark on SPEC).
  2. **NEMU functional sampling** (`riscv64_sampling_defconfig`, Linux 6.18.51,
     BBV profiling + SimPoint clustering + 2 GiB architectural checkpoints).
  3. **RTL Verilator** (`SIM_MEM_PROFILE=large`, zero extra AXI wait cycles,
     replaying NEMU Linux SimPoint checkpoints across `default`, `default-w4`,
     and `default-cache` on `ccc3fb3cf`).
  4. **FPGA replay / Ubuntu NFS netboot** (`fpga/mlk-cu08-ku15p/`,
     `verification/performance/fpga_replay.py`).
- **Workload coverage**: **119 benchmarks** across 5 suites -- CoreMark (1/1),
  Embench-IoT (17/19 ok in RV64 SE; 19/19 in RTL/FPGA), **SPEC CPU 2006 v1.2
  full suite (29/29: 12/12 INT + 17/17 FP)**, **SPEC CPU 2017 full rate (23/23:
  10/10 INT + 13/13 FP)**, and **SPEC CPU 2026 (49/52: 25/26 Rate + 24/26
  Speed)**; compiled with GCC/G++/GFortran 13.3 (`-O2 -march=rv64gc -mabi=lp64d
  -static`).

---

## 1. Top-Down Microarchitecture Analysis (TMA) Model

Both `sim/gsim/summarize_stats.py` (gem5) and `sim/gsim/perf_report.py` (RTL
PMU `dispatch_*` hardware counters) decompose total pipeline allocation slots
($S = W \times \text{cycles}$, where $W$ is preset rename/dispatch width) into
four Level-1 categories:

| TMA Category | gem5 O3 Formula | RTL PMU Formula | Physical Meaning |
|---|---|---|---|
| **Retiring** | $\text{commitInsts} / S$ | $\text{instr\_cnt} / S$ | Useful architectural work retired |
| **Bad Speculation** | $(\text{renamedInsts} - \text{commitInsts} + W \cdot \text{renSquash}) / S$ | $(\text{disp\_acc} - \text{instr\_cnt} + \text{unfilled\_flush} + \text{unfilled\_recov}) / S$ | Branch mispredicts & flushes |
| **Frontend Bound** | $(W \cdot \text{renIdle}) / S$ | $\text{unfilled\_empty} / S$ | I-cache/ITLB misses, fetch bubbles |
| **Backend Bound** | $1 - \text{Retiring} - \text{BadSpec} - \text{Frontend}$ | $1 - \text{Retiring} - \text{BadSpec} - \text{Frontend}$ | ROB/IQ/SQ stalls, L1D/L2/DRAM wait |

---

## 2. Executive Summary (6 Presets, Commit `046c95621`)

| Benchmark Suite | `default` | `default-w3` | `default-w4` | `default-cache` | `default-w4-cache` | `default-l2` |
|---|---:|---:|---:|---:|---:|---:|
| **CoreMark/MHz** (gem5, ROI) | **5.361** | **6.162** | **6.323** | **5.393** | **6.146** | **5.194** |
| **Embench-IoT (17)** Geomean IPC | **1.480** | **1.759** | **1.848** | **1.477** | **1.829** | **1.434** |
| **SPEC CPU 2017 (23/23 @ 50M)** Geomean IPC | **0.840** | **0.928** | **0.949** | **0.945** | **1.204** | **0.834** |
| - SPEC 2017 INT (10/10) Geomean IPC | 0.983 | 1.103 | 1.131 | 1.011 | **1.297** | 0.919 |
| - SPEC 2017 FP (13/13) Geomean IPC | 0.744 | 0.812 | 0.829 | 0.897 | **1.137** | 0.774 |
| **SPEC CPU 2026 (49/52 @ 50M)** Geomean IPC | **0.931** | **1.027** | **1.052** | **1.015** | **1.263** | **0.928** |
| - SPEC 2026 Rate (25/26) Geomean IPC | 0.923 | 1.021 | 1.045 | 1.042 | **1.307** | 0.953 |
| - SPEC 2026 Speed (24/26) Geomean IPC | 0.940 | 1.033 | 1.059 | 0.988 | **1.219** | 0.902 |
| **Est. SPECrate2017_int / GHz** (10/10) | **~0.765** | **~0.858** | **~0.880** | **~0.787** | **~1.009** | **~0.715** |
| **Est. SPECrate2017_fp / GHz** (13/13) | **~0.476** | **~0.520** | **~0.530** | **~0.574** | **~0.727** | **~0.495** |

### Width-Normalized Mean TMA Across Presets (gem5 @ 50M)

| Suite | Preset | Width | Retiring | Bad Spec | Frontend | Backend |
|---|---|---:|---:|---:|---:|---:|
| SPEC CPU 2017 (23) | `default` | 2 | 47.1% | 5.8% | 14.3% | 32.8% |
| SPEC CPU 2017 (23) | `default-w3` | 3 | 35.5% | 6.3% | 16.8% | 41.4% |
| SPEC CPU 2017 (23) | `default-w4` | 4 | 27.3% | 6.1% | 19.5% | 47.1% |
| SPEC CPU 2017 (23) | `default-cache` | 2 | **50.7%** | 10.5% | **12.7%** | **26.1%** |
| SPEC CPU 2017 (23) | `default-w4-cache` | 4 | 33.2% | 6.4% | 16.6% | 43.7% |
| SPEC CPU 2017 (23) | `default-l2` | 2 | 45.6% | 10.1% | 15.6% | 28.7% |
| SPEC CPU 2026 (49) | `default` | 2 | 51.9% | 5.9% | 13.2% | 29.1% |
| SPEC CPU 2026 (49) | `default-w3` | 3 | 38.9% | 6.9% | 16.5% | 37.7% |
| SPEC CPU 2026 (49) | `default-w4` | 4 | 30.0% | 6.8% | 19.5% | 43.8% |
| SPEC CPU 2026 (49) | `default-cache` | 2 | **55.4%** | 9.5% | **11.2%** | **23.9%** |
| SPEC CPU 2026 (49) | `default-w4-cache` | 4 | 35.1% | 6.5% | 17.3% | 41.2% |
| SPEC CPU 2026 (49) | `default-l2` | 2 | 51.3% | 9.4% | 13.8% | 25.4% |

**Key Top-Down Findings**:
1. **64-entry ROB / 96 PRF / 12-16 RS + L1 prefetchers + 512-entry 4-way BTB +
   FE/BE/LSU tuning** raised `default` Retiring on SPEC 2017 from
   `37.7% -> 47.1%` (+9.4 pp), boosting SPEC 2017 Geomean IPC by **+24.6%**
   (`0.674 -> 0.840`) and SPEC 2026 by **+20.8%** (`0.771 -> 0.931`).
2. **4-wide scaling on `default-w4`**: Even with 16 KiB L1I/L1D and no L2,
   `default-w4` now hits **`6.323` CM/MHz**, **`1.848` Embench GM** (beating
   32-ROB `default-w4-cache`), **`0.949` SPEC 2017** (`~0.880` INT/GHz), and
   **`1.052` SPEC 2026**.
3. **Next headroom**: Combining the 64-ROB / 96-PRF / 16-RS backend with a
   larger cache hierarchy (`L1 32-64 KiB + L2 512 KiB`) is expected to push
   `SPECrate2017_int / GHz` well past **`1.10+`**.

---

## 3. SPEC CPU 2017 -- Full 23/23 Rate Suite (@ 50M Instructions)

| Benchmark | Class | `default` | `default-w3` | `default-w4` | `default-cache` | `default-w4-cache` | `default-l2` | `default` TMA (Ret / BS / FE / BE %) |
|---|---|---:|---:|---:|---:|---:|---:|---|
| `500.perlbench_r` | INT | 0.900 | 0.982 | 1.036 | 1.018 | **1.335** | 0.951 | 45.0 / 12.4 / 19.7 / 22.9 |
| `502.gcc_r` | INT | 1.069 | 1.186 | 1.217 | 1.104 | **1.509** | 1.014 | 53.4 / 7.1 / 15.0 / 24.5 |
| `503.bwaves_r` | FP | 0.566 | 0.588 | 0.592 | 0.615 | **0.638** | 0.491 | 28.3 / 0.8 / 5.6 / 65.3 |
| `505.mcf_r` | INT | 1.644 | 2.042 | **2.141** | 1.204 | 2.009 | 1.195 | 82.2 / 2.1 / 5.6 / 10.0 |
| `507.cactuBSSN_r` | FP | 1.129 | 1.278 | 1.307 | 1.193 | **1.739** | 1.047 | 56.4 / 7.5 / 14.5 / 21.6 |
| `508.namd_r` | FP | 1.575 | 1.924 | **1.957** | 0.986 | 1.888 | 0.958 | 78.7 / 3.5 / 6.7 / 11.1 |
| `510.parest_r` | FP | 1.167 | 1.328 | 1.371 | 1.266 | **1.555** | 1.214 | 58.3 / 6.3 / 14.2 / 21.2 |
| `511.povray_r` | FP | 0.892 | 0.991 | 1.015 | 1.105 | **1.611** | 0.986 | 44.6 / 3.9 / 24.1 / 27.5 |
| `519.lbm_r` | FP | 0.190 | 0.190 | **0.190** | 0.190 | 0.190 | 0.141 | 9.5 / 0.3 / 4.4 / 85.8 |
| `520.omnetpp_r` | INT | 0.843 | 0.923 | 0.944 | 1.086 | **1.499** | 0.919 | 42.1 / 7.7 / 22.5 / 27.6 |
| `521.wrf_r` | FP | 0.348 | 0.356 | 0.358 | 1.092 | **1.248** | 0.705 | 17.4 / 2.2 / 7.7 / 72.8 |
| `523.xalancbmk_r` | INT | 0.645 | 0.696 | 0.713 | 1.039 | **1.426** | 0.875 | 32.3 / 5.0 / 27.5 / 35.3 |
| `525.x264_r` | INT | 1.385 | 1.615 | **1.648** | 1.041 | 1.147 | 1.025 | 69.3 / 0.2 / 7.5 / 23.0 |
| `526.blender_r` | FP | 1.116 | 1.278 | 1.308 | 1.350 | **1.654** | 1.186 | 55.8 / 4.4 / 5.9 / 33.9 |
| `527.cam4_r` | FP | 0.806 | 0.839 | 0.869 | 1.032 | **1.276** | 0.871 | 40.3 / 6.8 / 26.1 / 26.7 |
| `531.deepsjeng_r` | INT | 0.430 | 0.431 | **0.432** | 0.430 | 0.432 | 0.325 | 21.5 / 0.7 / 8.5 / 69.3 |
| `538.imagick_r` | FP | 1.365 | 1.509 | 1.536 | 1.437 | **1.588** | 1.343 | 68.3 / 3.8 / 8.9 / 19.0 |
| `541.leela_r` | INT | 1.425 | 1.678 | 1.723 | 1.521 | **1.807** | 1.426 | 71.2 / 7.9 / 4.7 / 16.2 |
| `544.nab_r` | FP | 0.894 | 0.964 | **0.982** | 0.808 | 0.875 | 0.801 | 44.7 / 2.5 / 10.1 / 42.7 |
| `548.exchange2_r` | INT | 1.307 | 1.542 | 1.533 | 1.240 | **1.618** | 1.188 | 65.4 / 12.4 / 10.4 / 11.8 |
| `549.fotonik3d_r` | FP | 0.436 | 0.470 | 0.483 | 0.798 | **1.085** | 0.685 | 21.8 / 5.7 / 38.1 / 34.4 |
| `554.roms_r` | FP | 0.644 | 0.709 | 0.735 | 0.899 | **1.335** | 0.802 | 32.2 / 8.7 / 30.9 / 28.2 |
| `557.xz_r` | INT | 0.887 | 0.967 | 1.005 | 0.869 | **1.075** | 0.826 | 44.3 / 21.7 / 11.1 / 22.8 |
| **Geomean ALL (23)** | | **0.840** | **0.928** | **0.949** | **0.945** | **1.204** | **0.834** | |
| **Geomean INT (10)** | | **0.983** | **1.103** | **1.131** | **1.011** | **1.297** | **0.919** | |
| **Geomean FP (13)** | | **0.744** | **0.812** | **0.829** | **0.897** | **1.137** | **0.774** | |

---

## 4. RTL Verilator Evaluation (Commit `046c95621`)

### 4.0 Bare-Metal RTL CoreMark & Dhrystone (Measured ROI Cycles)

| Preset / XLEN | DMIPS / MHz | CoreMark / MHz | CoreMark IPC | CoreMark ROI Cycles (2 iter) | Gain vs Prior Baseline |
|---|---:|---:|---:|---:|---:|
| `default` / RV32 | **1.96-2.42** | **5.9034** | 1.4661 | 338,789 | +13.1% (`5.2173`) |
| `default` / RV64 | **2.11-2.68** | **5.6709** | 1.4876 | 352,675 | +18.8% (`4.7743`) |
| `default-w4` / RV64 | **2.47-3.56** | **7.0576** | 1.8514 | 283,383 | +26.5% (`5.5781`) |

### 4.1 Three-Preset RTL SPEC SimPoint (5M-ROI, `kmax=2`, 100% Weight Coverage)

| Benchmark | RTL `default` | RTL `default-w4` | RTL `default-cache` |
|---|---:|---:|---:|
| `519.lbm_r` | 0.3537 | **0.3618** | 0.3467 |
| `531.deepsjeng_r` | 0.4213 | **0.4360** | 0.4064 |
| `557.xz_r` | 0.4098 | **0.4243** | 0.3916 |
| `706.stockfish_r` | 1.7248 | **2.1233** | 1.4991 |
| `707.ntest_r` | 0.7887 | **0.8231** | 0.7661 |
| `708.sqlite_r` | 0.6182 | **0.6845** | 0.6573 |
| `777.zstd_r` | 1.1888 | **1.3590** | 1.0799 |
| **Geomean (7)** | **0.6707** | **0.7284** | **0.6421** |

### 4.2 High-Precision SimPoint (50M-ROI, `kmax=6`, 500K Interval + 500K Warmup) & Real RTL PMU TMA

| Benchmark | Clusters Passed | Weight Cov. | RTL `default` IPC | RTL `default-w4` IPC | `default` RTL PMU TMA (Ret / BS / FE / BE %) |
|---|---|---:|---:|---:|---|
| `519.lbm_r` | 4 / 5 | 96.9% | **0.3606** | **0.3703** | 18.1 / 1.9 / 13.9 / 66.1 |
| `557.xz_r` | 3 / 6 | 94.9% | **0.4090** | **0.4236** | 20.5 / 2.6 / 19.2 / 57.7 |
| `706.stockfish_r` | 5 / 6 | 98.0% | **0.9617** | **0.9945** | 50.5 / 1.5 / 3.4 / 44.6 |
| `708.sqlite_r` | 6 / 6 | 100.0% | **0.6489** | **0.7281** | 32.5 / 6.4 / 49.8 / 11.3 |
| `777.zstd_r` | 4 / 4 | 100.0% | **1.1797** | **1.3477** | 59.0 / 19.8 / 17.2 / 4.0 |

### 4.3 Geekbench 5.4.1 Preview Linux SimPoint (AES-XTS Marker Window, 3 RTL Presets)

Because `geekbench_riscv64` is a dynamically linked glibc binary, it runs under
Linux SimPoint (`k=4`, 5M-instruction `geekbench-aes-marker-window`, 92.0%
weight coverage across 3/4 passing clusters):

| Preset | Weight Cov. | RTL IPC | RTL PMU TMA (Ret / BS / FE / BE %) |
|---|---:|---:|---|
| `default` | 92.0% | **0.6950** | 34.8 / 0.5 / 2.8 / 62.0 |
| `default-w4` | 92.0% | **0.6994** | 17.5 / 0.2 / 2.9 / 79.5 |
| `default-cache` | 92.0% | **0.6905** | 34.5 / 1.1 / 3.2 / 61.2 |

### 4.4 Real RTL Simulation (`cf58640f3`: Bare-metal, Linux Sim, and SPEC SimPoint)

Measured directly on Verilator RTL (`cf58640f3`: dual-issued Sv39 translated
loads + Channel B Hit-Under-Miss, 64-bit coalesced RVV loads/stores, PTW walk
cache, selective `SFENCE.VMA`, non-blocking L1D write-miss allocation, ITT
stride extrapolation, TAGE cold-fill seeding, and RNU/ROU/BPU area cuts) for
bare-metal (`abstract-machine` / `embench-baremetal`) and NEMU Linux 6.18.51
checkpoints (`sim/gsim/linux_sim_bench.py`, `sim/gsim/spec_simpoint.py`):

| Environment | Preset / XLEN | DMIPS/MHz | CM/MHz | Embench-IoT (vs KU5P) | RTL SPECrate 2006/2017/2026 (INT/FP / GHz) |
|---|---|---:|---:|---:|---:|
| Bare-metal sim | `default` / RV32 | 1.81-2.28 | 5.8632 | 2.0134x *(19/19)* | - |
| Bare-metal sim | `default` / RV64 | 2.00-2.62 | 5.6396 | 2.0487x *(19/19)* | - |
| Bare-metal sim | `default-w4` / RV64 | 2.46-3.33 | 7.0254 | 2.7078x *(19/19)* | - |
| Linux sim | `default` / RV32 | 1.32-1.65 | 4.4489 | 1.5275x *(19/19)* | - |
| Linux sim | `default` / RV64 | 1.56-2.15 | 3.4355 | 1.7278x *(19/19)* | 4.14/3.25, 0.49/0.45, 0.24/0.23 |
| Linux sim | `default-w4` / RV64 | 1.74-2.44 | 3.9872 | 2.1133x *(19/19)* | 4.59/3.55, 0.55/0.51, 0.31/0.26 |

Compared to `b2caaa2ad`, the Sv39 dual-load / Hit-Under-Miss LSU, PTW walk cache,
and BPU/L1 upgrades deliver broad Linux-mode gains across every suite:
Linux-sim CoreMark rises to **`4.4489` / `3.4355` / `3.9872`** (`+3.1%` / `+2.1%` /
`+3.4%`), Linux-sim Embench-IoT jumps to **`1.5275x` / `1.7278x` / `2.1133x`**
(`+3.8%` / `+4.3%` / **`+10.6%`**), and all 29/29 SPEC CPU 2006 benchmarks improve
on both presets (`4.01/3.11 -> 4.14/3.25` on `default`, `4.37/3.38 -> 4.59/3.55`
on `default-w4`, `+4.1%` / `+4.9%` overall).
Suite coverage in Linux-sim `SPECrate` now reaches **100% SimPoint cluster-weight
coverage** across every measured benchmark: **29/29** on SPEC CPU 2006 (`12/12` INT,
`17/17` FP), **23/23** on SPEC CPU 2017 (`10/10` INT, `13/13` FP; geomean IPC
`0.6760` / `0.7597` -- note `b2caaa2ad`'s `0.54/0.44` and `0.58/0.46` covered
`22/23` with partial `37.5%` weight on `541.leela_r`; at identical passing
SimPoints, `cf58640f3` improves SPEC 2017 IPC by **`+4.58%` / `+5.45%`**), and
**21/26** scored (`13/14` INT, `8/12` FP; **25/26** SimPoint IPC **`0.8585` /
`1.0308`**, `+4.65%` common-point gain on `default-w4`) on SPEC CPU 2026.

#### 4.4.1 SPEC CPU 2006 v1.2 Full 29/29 Real-RTL SimPoint & `SPECrate2006` Breakdown

All 29 SPEC CPU 2006 v1.2 benchmarks (`sim/gsim/spec_configs/raptor-cpu2006-rv64.cfg`,
`-O2 -march=rv64gc -mabi=lp64d -static`) pass real-RTL Verilator 5.054 Linux SimPoint replay
(`5M` ROI, `250K` interval + `250K` warmup, `kmax=2`, `58/58` SimPoints at `100%` weight coverage)
on both `default` and `default-w4`. Dynamic `ref` instruction counts execute every `speccmds.cmd`
invocation under `qemu-system-riscv64 -plugin insn_count.so` (minus the `1.513B`-instruction
empty-boot baseline):

| Benchmark | Suite | `reftime` [s] | RV64 `ref` Insts [$10^9$] | RTL `default` IPC | RTL `default-w4` IPC | `default` / GHz | `default-w4` / GHz |
|---|---|---:|---:|---:|---:|---:|---:|
| `400.perlbench` | INT | 9,770 | 2,607.64 | 0.5462 | 0.6027 | 2.046 | 2.258 |
| `401.bzip2` | INT | 9,650 | 3,058.61 | 0.4227 | 0.4444 | 1.334 | 1.402 |
| `403.gcc` | INT | 8,050 | 1,238.72 | 1.3034 | 1.7206 | 8.470 | 11.182 |
| `429.mcf` | INT | 9,120 | 293.85 | 0.6769 | 0.7355 | 21.008 | 22.828 |
| `445.gobmk` | INT | 10,490 | 2,050.32 | 0.6054 | 0.6251 | 3.098 | 3.198 |
| `456.hmmer` | INT | 9,330 | 3,740.92 | 0.7286 | 0.7720 | 1.817 | 1.925 |
| `458.sjeng` | INT | 12,100 | 2,953.26 | 0.4266 | 0.4415 | 1.748 | 1.809 |
| `462.libquantum` | INT | 20,720 | 2,152.40 | 1.1059 | 1.1920 | 10.646 | 11.474 |
| `464.h264ref` | INT | 22,130 | 5,685.21 | 0.5657 | 0.6177 | 2.202 | 2.404 |
| `471.omnetpp` | INT | 6,250 | 652.81 | 0.8468 | 0.9853 | 8.107 | 9.433 |
| `473.astar` | INT | 7,020 | 996.86 | 0.6137 | 0.6531 | 4.322 | 4.599 |
| `483.xalancbmk` | INT | 6,900 | 992.66 | 0.9392 | 1.1550 | 6.529 | 8.028 |
| `410.bwaves` | FP | 13,590 | 1,603.36 | 0.4528 | 0.4729 | 3.838 | 4.008 |
| `416.gamess` | FP | 19,580 | 6,915.70 | 0.6243 | 0.6608 | 1.768 | 1.871 |
| `433.milc` | FP | 9,180 | 972.10 | 0.4836 | 0.5132 | 4.567 | 4.846 |
| `434.zeusmp` | FP | 9,100 | 1,537.95 | 0.4128 | 0.4281 | 2.442 | 2.533 |
| `435.gromacs` | FP | 7,140 | 1,369.05 | 0.7334 | 0.7545 | 3.825 | 3.935 |
| `436.cactusADM` | FP | 11,950 | 2,911.09 | 0.8894 | 0.9846 | 3.651 | 4.042 |
| `437.leslie3d` | FP | 9,400 | 1,864.82 | 0.4229 | 0.4398 | 2.132 | 2.217 |
| `444.namd` | FP | 8,020 | 1,757.78 | 1.0389 | 1.1751 | 4.740 | 5.361 |
| `447.dealII` | FP | 11,440 | 2,446.32 | 0.6707 | 0.7615 | 3.136 | 3.561 |
| `450.soplex` | FP | 8,340 | 783.89 | 0.7334 | 0.7873 | 7.803 | 8.377 |
| `453.povray` | FP | 5,320 | 1,127.04 | 0.6635 | 0.6836 | 3.132 | 3.227 |
| `454.calculix` | FP | 8,250 | 6,136.81 | 0.7037 | 0.7620 | 0.946 | 1.024 |
| `459.GemsFDTD` | FP | 10,610 | 1,655.61 | 0.6250 | 0.6882 | 4.005 | 4.411 |
| `465.tonto` | FP | 9,840 | 2,448.03 | 0.7282 | 0.8029 | 2.927 | 3.227 |
| `470.lbm` | FP | 13,740 | 883.39 | 0.3679 | 0.3815 | 5.722 | 5.934 |
| `481.wrf` | FP | 11,170 | 3,071.43 | 0.7546 | 0.8012 | 2.744 | 2.914 |
| `482.sphinx3` | FP | 19,490 | 3,506.35 | 0.6446 | 0.9486 | 3.583 | 5.273 |
| **Geomean ALL (29)** | | | | **0.6487** | **0.7117** *(+9.7%)* | **3.595** | **3.945** |
| **Geomean INT (12)** | | | | **0.6903** | **0.7640** *(+10.7%)* | **4.144** | **4.586** |
| **Geomean FP (17)** | | | | **0.6208** | **0.6770** *(+9.1%)* | **3.253** | **3.547** |

### 4.5 Live FPGA Hardware Linux (50 MHz Core, 333 MHz DDR4 UI)

Measured directly on KU5P and KU15P boards running Ubuntu 26.10 RVA23 Linux at `cf58640f3`
(Dhrystone 200k strict/standard, 2000-iteration official CoreMark -- `3.9152` / `4.6535` CM/MHz
at 3000-iteration `>10 s` validation -- 19/19 Embench-IoT, and all 78/78 SPEC CPU 2006/2017/2026
`test` workloads staged in DDR4 RAM `tmpfs`):

| Board | Preset / XLEN | DMIPS/MHz | CoreMark/MHz | Embench-IoT (vs KU5P) | SPECrate 2006/2017/2026 (INT/FP / GHz) |
|---|---|---:|---:|---:|---:|
| KU5P | `default` / RV64 | 1.51-2.15 | 3.8925 | 1.1991x *(19/19)* | 3.28/2.37, 0.53/0.30, 0.16/0.17 |
| KU15P | `default-w4` / RV64 | 1.70-2.47 | 4.6844 | 1.4154x *(19/19)* | 3.07/2.36, 0.53/0.31, 0.16/0.17 |

Live Ubuntu 26.10 (RVA23) full-workload SPEC CPU 2006, 2017, and 2026 `test` hardware runs on real
DDR4 (no L2 cache; `9.28T` retired instructions across `156/156` runs, `100% rc=0`) at `cf58640f3`:
- **KU5P SPEC CPU 2006 `test` (`default / RV64`)**: **29/29** workloads (`100% rc=0`), **559.35B
  instructions** / 1.090T cycles over 6.05h, geomean IPC `0.4888` (`+81.3%` vs prior `0.2696`;
  INT `0.5469` / FP `0.4516`, aggregate IPC `0.5134`), e.g., `462.libquantum` `0.8919`,
  `401.bzip2` `0.8081`, `447.dealII` `0.7900`, `456.hmmer` `0.7845`, `482.sphinx3` `0.7381`
  (**`3.28 / 2.37` / GHz**).
- **KU15P SPEC CPU 2006 `test` (`default-w4 / RV64`)**: **29/29** workloads (`100% rc=0`),
  **563.04B instructions** / 1.100T cycles over 6.11h, geomean IPC `0.4743` (`+66.9%` vs prior
  `0.2841`; INT `0.5108` / FP `0.4501`, aggregate IPC `0.5119`), e.g., `447.dealII` `0.8516`,
  `401.bzip2` `0.8358`, `462.libquantum` `0.8352`, `456.hmmer` `0.8071`, `482.sphinx3` `0.7439`,
  `464.h264ref` `0.6845` (**`3.07 / 2.36` / GHz**).
- **KU5P SPEC CPU 2017 `test` (`default / RV64`)**: **23/23** workloads (`100% rc=0`), **1.352T
  instructions** / 1.985T cycles over 11.03h (down from 27.0h), geomean IPC `0.5527` (`+118.2%`
  vs prior `0.2533`; INT `0.6773` / FP `0.4726`, aggregate IPC `0.6811`), e.g., `525.x264_r`
  `1.2691`, `541.leela_r` `0.9309`, `557.xz_r` `0.8232`, `548.exchange2_r` `0.7762`
  (**`0.53 / 0.30` / GHz**).
- **KU15P SPEC CPU 2017 `test` (`default-w4 / RV64`)**: **23/23** workloads (`100% rc=0`),
  **1.356T instructions** / 1.930T cycles over 10.72h (down from 24.7h), geomean IPC `0.5622`
  (`+103.6%` vs prior `0.2761`; INT `0.6855` / FP `0.4826`, aggregate IPC `0.7030`), e.g.,
  `525.x264_r` `1.5321`, `541.leela_r` `0.9870`, `557.xz_r` `0.8887`, `548.exchange2_r` `0.8113`
  (**`0.53 / 0.31` / GHz**).
- **KU5P SPEC CPU 2026 `test` (`default / RV64`)**: **26/26** workloads (`100% rc=0`), **2.717T
  instructions** / 3.251T cycles over 18.06h (down from 32.0h), geomean IPC `0.5804` (`+117.2%`
  vs prior `0.2672`; INT `0.6266` / FP `0.5306`, aggregate IPC `0.8359`), e.g., `706.stockfish_r`
  `1.2615`, `772.marian_r` `1.0777` (1.76T insts), `707.ntest_r` `0.9056`, `750.sealcrypto_r`
  `0.8896`, `729.abc_r` `0.8378` (**`0.16 / 0.17` / GHz** across `13/14` INT + `8/12` FP scored).
- **KU15P SPEC CPU 2026 `test` (`default-w4 / RV64`)**: **26/26** workloads (`100% rc=0`),
  **2.731T instructions** / 3.287T cycles over 18.26h (down from 31.2h), geomean IPC `0.5708`
  (`+107.6%` vs prior `0.2749`; INT `0.6347` / FP `0.5044`, aggregate IPC `0.8311`), e.g.,
  `706.stockfish_r` `1.3991`, `772.marian_r` `1.1131` (1.76T insts), `707.ntest_r` `0.9559`,
  `750.sealcrypto_r` `0.8547`, `777.zstd_r` `0.7749` (**`0.16 / 0.17` / GHz** across `13/14` INT
  + `8/12` FP scored).
Multi-outstanding DDR4 reads, non-blocking write-miss/`Zicboz` MSHRs, Sv39 dual-issued loads +
Channel-B Hit-Under-Miss, PTE walk caching, and RAM `tmpfs` isolation lift DRAM-heavy workloads
over `5x` (`507.cactuBSSN_r` `0.065 -> 0.3528/0.3259`, `709.cactus_r` `0.0609 -> 0.3418/0.2846`);
without an L2 cache, pointer-chasing workloads such as `429.mcf` (`0.2432` vs `0.1791`) track
per-board DDR4 controller latency rather than issue width.

#### 4.5.1 Dual-Board Geekbench 5.4.1 Preview (`9fa3c7046`, Ubuntu 26.10, 50 MHz)

Full 42-workload (`21` Single-Core + `21` Multi-Core, 1 warmup + 4 timed iterations each,
staged in RAM `tmpfs`) **Geekbench 5.4.1 Preview** CPU runs on commit `9fa3c7046` across
both FPGA platforms (`50 MHz` core, `1` hart):

| Board | Preset / Cache | SC / MC | Est. (`~ / GHz`) | Runtime | vs Prior `default-w4` |
|---|---|---:|---:|---:|---:|
| KU5P | `default`/RV64 (no L2) | **2 / 2** | `~1.83/1.84` (`~36.6/GHz`) | 14.38 h | **+10.0% / +12.4%** |
| KU15P | `default-w4-l2`/RV64 (512K L2) | **2 / 2** | `~2.29/2.26` (`~45.5/GHz`) | 12.63 h | **+30.4% / +32.5%** |

- **Linux microarchitecture & L2 gains**: Even 2-wide KU5P `default` (no L2) surpasses the
  earlier `default-w4` KU15P baseline by `+10.0%` SC / `+12.4%` MC geomean throughput, while
  4-wide `default-w4-l2` (512 KiB L2) delivers **`+30.4%` SC / `+32.5%` MC** over prior
  `default-w4` and **`+18.6%` SC / `+17.9%` MC** (median `+27.6%` / `+26.6%`) over KU5P
  `default`.
- **Representative Single-Core sub-workload rates (`KU5P default` -> `KU15P default-w4-l2`,
  speedup vs prior `default-w4`)**: `Clang` `17.3 -> 23.6 lines/s` (score `1 -> 3`,
  **`5.00x`**), `SQLite` `459.1 -> 682.9 rows/s` (score `1 -> 2`, **`3.29x`**), `AES-XTS`
  `624.2 -> 677.9 KB/s` (**`1.69x`** SC / **`1.75x`** MC), `Text Compression` `36.6 -> 37.7 KB/s`
  (score `5 -> 7`, **`1.61x`**), `Rigid Body Physics` `18.0 -> 22.4 FPS` (score `2 -> 4`,
  **`1.49x`**), `N-Body Physics` `2.58 -> 2.82 Kpairs/s` (**`1.35x`** SC / **`1.70x`** MC),
  and `PDF / Text / HTML5 / Image Compression` `+52%` to `+71%` over no-L2 `default`.

---

## 5. `riscv100.top` Leaderboard Scorecard & Commercial Positioning

The table below compares Raptor (`046c95621`) against published commercial and
open-source cores tracked by [riscv100.top](https://riscv100.top/)
(BenchCouncil) and vendor disclosures.

> **Methodology & caveats**:
> - **ISA & Toolchain**: RV64GC (`-O2 -march=rv64gc -mabi=lp64d -static`,
>   GCC/G++/GFortran 13.3). Official vendor CoreMark/SPEC submissions typically
>   use `-O3 -flto` or PGO (+10%-25%).
> - **SPECrate2017_int / GHz (10/10)** and **SPECrate2017_fp / GHz (13/13)** are
>   **estimated** from full 23/23 50M-instruction aligned gem5 SE runs using
>   official SPEC `refrate` reference times and reference dynamic instruction
>   counts (not an official SPEC submission).

| Processor | ISA / Arch | Issue Width | CoreMark / MHz | SPECrate2017_int / GHz | SPECrate2017_fp / GHz | Positioning Notes |
|---|---|---:|---:|---:|---:|---|
| SiFive Rocket | RV64 In-Order | 1 | 2.3-2.75 | ~0.25-0.35 | ~0.20-0.30 | Scalar 5-stage in-order |
| ARM Cortex-A55 | ARMv8 In-Order | 2 | 3.0-4.0 | 0.5-0.7 | ~0.45-0.65 | Improved in-order |
| SiFive U74 | RV64 In-Order | 2 | 4.9-5.7 | 0.7-0.9 | ~0.6-0.8 | Dual-issue app core |
| **Raptor `default`** | **RV64 OoO** | **2** | **5.67** *(RTL)* | **~0.77** *(10/10 est.)* | **~0.48** *(13/13 est.)* | 2W, 32 ROB, 16K L1+PF, 512 BTB |
| **Raptor `default-l2`** | **RV64 OoO** | **2** | **5.19** *(gem5)* | **~0.72** *(10/10 est.)* | **~0.50** *(13/13 est.)* | 2W, 32 ROB, 16K L1+PF, 512K L2 |
| **Raptor `default-cache`** | **RV64 OoO** | **2** | **5.39** *(gem5)* | **~0.79** *(10/10 est.)* | **~0.57** *(13/13 est.)* | 2W, 32 ROB, 128K L1+PF |
| **Raptor `default-w3`** | **RV64 OoO** | **3** | **6.16** *(gem5)* | **~0.86** *(10/10 est.)* | **~0.52** *(13/13 est.)* | 3W, 64 ROB, 16K L1+PF, 512 BTB |
| **Raptor `default-w4`** | **RV64 OoO** | **4** | **7.10** *(RTL)* | **~0.88** *(10/10 est.)* | **~0.53** *(13/13 est.)* | 4W, 64 ROB, 16K L1+PF, 512 BTB |
| **Raptor `default-w4-cache`** | **RV64 OoO** | **4** | **6.15** *(gem5)* | **~1.01** *(10/10 est.)* | **~0.73** *(13/13 est.)* | 4W, 32 ROB, 128K L1+PF, 512 BTB |
| ARM Cortex-A72 | ARMv8 OoO | 3 | 4.7-5.0 | 1.0-1.2 | ~0.9-1.2 | Classic 3-wide OoO + L2 |
| XiangShan Yanqihu | RV64 OoO | 6 | 5.3 (-O2) | ~1.0-1.2 | ~1.0-1.3 | 1st-gen XiangShan (-O2) |
| SonicBOOM (v3) | RV64 OoO | 3-4 | 6.2-6.9 | ~1.0-1.3 | ~0.9-1.2 | Open-source OoO (L1+L2) |
| XuanTie C910 / C920 | RV64 OoO | 3 | 7.1-7.2+ | 1.2-1.6 | ~1.2-1.7 | Commercial 3W OoO (64K L1+L2) |
| SiFive P550 | RV64 OoO | 3 | 8.0+ | 1.2-1.4 | ~1.2-1.5 | Commercial 3W OoO (32K L1+256K L2) |
| ARM Cortex-A76 | ARMv8 OoO | 4 | 5.0-6.0+ | ~1.5-1.8 | ~1.6-2.0 | 4W OoO, 128 ROB, 64K L1+512K L2 |
| XiangShan Nanhu / KMH | RV64 OoO | 6-8 | 7.0-9.0+ | 2.0-2.5+ | ~2.0-2.8+ | Wide open-source OoO (64K L1+1M L2) |

---

## 6. PPA: Open-PDK STA and FPGA Implementation

### 6.1 Methodology, Boundary & Open-PDK Corners

Whole-cluster ASIC PPA is evaluated continuously in GitHub Actions
(`.github/workflows/sta.yaml`) and locally via `make sta`, synthesizing the full
`rapt` cluster (`rapt_core` + L1s + `rapt_l2_subsystem` + CLINT + PLIC + DM/DTM)
with `Yosys` (`yosys-slang` native SystemVerilog frontend) and `OpenSTA` under
`MEMORY=sram` (1RW cache/predictor arrays mapped to OpenRAM behavioral Liberty
stubs):

- **Open PDK libraries & gate-equivalent (`NAND2`) normalization**:
  - **ASAP7 (`asap7`)**: 7 nm predictive FinFET RVT TT (`0.7 V`, `NAND2 = 0.08748 um^2`).
  - **NanGate45 (`nangate45`)**: 45 nm FreePDK45 open cell library (`1.1 V`, `NAND2 = 0.798 um^2`).
  - **SKY130HD (`sky130hd`)**: 130 nm SkyWater `sky130_fd_sc_hd__tt_025C_1v80`
    (`1.8 V`, `NAND2 = 5.004 um^2`).
- **Constraints & scope caveats**: Pre-layout synthesis uses an ideal clock
  network without wire parasitics or clock-tree synthesis (CTS), and `2.0 ns`
  external I/O delay (`50 MHz` / `20 ns` target on RV32 `asap7` and `nangate45`;
  `25 MHz` / `40 ns` target on RV64 and `sky130hd`). Consequently:
  1. **Overall vs. Reg-to-Reg Fmax**: Overall `Fmax` includes `jtag_trst_n` and
     `reset` input-to-flop paths; internal register-to-register `Fmax` is
     substantially higher (e.g., `307.39 MHz` vs `230.59 MHz` on `small/RV32`
     ASAP7, and `150.76 MHz` vs `120.26 MHz` on `default/RV32` NanGate45).
  2. **SKY130HD pre-CTS fanout cap (`32.65 MHz`)**: Without pre-CTS buffer-tree
     insertion, a high-fanout unbuffered control flip-flop (`sky130_fd_sc_hd__dfxtp_1`)
     extrapolates to `25.20 ns` `CLK->Q` + `5.43 ns` setup (`30.63 ns` min
     period = `32.65 MHz`).
  3. **Power**: Vectorless OpenSTA activity propagation evaluated at each job's
     target clock (`50 MHz` or `25 MHz`), so RV64 (`25 MHz`) switching/internal
     power is evaluated at half the toggle frequency of RV32 (`50 MHz`) on
     ASAP7 and NanGate45.

### 6.2 Multi-PDK & Multi-Config Whole-Cluster STA (`rapt`, `MEMORY=sram`)

| Config / XLEN | Commit | PDK | Target | Overall Fmax | Reg2Reg Fmax | Area (`um^2`) | Area (`kGE`) | Cells (Seq %) | Power: Total (Int / Sw / Leak `mW`) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| `small` / RV32 | `208295c39` | `asap7` | 50 MHz | **230.59 MHz** | **307.39 MHz** | 99,511 | 1,138 | 621,337 (21.9%) | **4.36** (3.98 / 0.25 / 0.12) |
| `small` / RV32 | `208295c39` | `nangate45` | 50 MHz | **213.59 MHz** | **225.43 MHz** | 927,396 | 1,162 | 576,793 (29.2%) | **42.7** (21.3 / 0.40 / 20.9) |
| `small` / RV32 | `208295c39` | `sky130hd` | 25 MHz | **32.65 MHz** | **32.65 MHz** | 4,630,248 | 925 | 420,512 (37.6%) | **71.6** (70.5 / 1.14 / 0.002) |
| `small` / RV64 | `208295c39` | `asap7` | 25 MHz | **210.47 MHz** | **273.33 MHz** | 116,537 | 1,332 | 738,823 (20.8%) | **2.41** (2.17 / 0.10 / 0.14) |
| `small` / RV64 | `208295c39` | `nangate45` | 25 MHz | **176.68 MHz** | **221.32 MHz** | 1,099,188 | 1,377 | 704,014 (27.4%) | **36.9** (11.9 / 0.26 / 24.8) |
| `small` / RV64 | `208295c39` | `sky130hd` | 25 MHz | **32.65 MHz** | **32.65 MHz** | 5,593,609 | 1,118 | 525,735 (34.5%) | **79.5** (78.2 / 1.32 / 0.002) |
| `default` / RV32 *(no-VPU)* | `8272b1d1` | `asap7` | 50 MHz | **213.00 MHz** | - | 85,421 | 976 | 547,898 | **14.3** |
| `default` / RV32 *(no-VPU)* | `8272b1d1` | `nangate45` | 50 MHz | **159.29 MHz** | - | 788,767 | 988 | 531,739 | **63.4** |
| `default` / RV32 *(no-VPU)* | `8272b1d1` | `sky130hd` | 25 MHz | **36.21 MHz** | - | 4,362,351 | 872 | 465,995 | **38.7** |
| `default` / RV64 *(no-VPU)* | `8272b1d1` | `asap7` | 25 MHz | **176.92 MHz** | - | 114,311 | 1,307 | 765,181 | **24.7** |
| `default` / RV64 *(no-VPU)* | `8272b1d1` | `nangate45` | 25 MHz | **127.75 MHz** | - | 1,095,510 | 1,373 | 740,239 | **102.0** |
| `default` / RV64 *(no-VPU)* | `8272b1d1` | `sky130hd` | 25 MHz | **30.30 MHz** | - | 6,103,994 | 1,220 | 642,968 | **137.0** |
| `default` / RV32 *(V 1.0 + 16K L1s)* | `b67143875` | `nangate45` | 50 MHz | **120.26 MHz** | **150.76 MHz** | 4,814,790 | 6,034 | *(incl. 38 SRAMs, 21.7% seq)* | **518.0** (286 / 143 / 89.3) |

> **Preset note**: Starting at `f82c2e86` (`2026-09-06`), `.github/workflows/sta.yaml`
> runs the 6-way `{rv32, rv64} x {asap7, nangate45, sky130hd}` matrix on
> `RAPT_CONFIG=small` (single-issue + F/D + V-capable cluster, 512 B/256 B L1s,
> 8 SRAM macros) to stay within GitHub-hosted runner timeouts; `8272b1d1` is the
> final 6-way CI run on `RAPT_CONFIG=default` prior to RVV 1.0 integration, and
> `b67143875` records full-cluster `default/RV32` STA with `VLEN=128` VPU,
> 512-entry 4-way BTB, 3x1024 TAGE, and 16 KiB L1I/L1D (38 OpenRAM 1RW macros =
> `1.018 mm^2` placeholder macro area + `3.797 mm^2` standard cells).

### 6.3 GitHub Actions CI PPA Evolution Across Architectural Milestones

Key checkpoints from `.github/workflows/sta.yaml` (`Fmax [MHz] / Area [kGE] / Power [mW]`):

| Date | Commit | Preset & Architectural Milestone | NG45 RV32 | NG45 RV64 | ASAP7 RV32 | ASAP7 RV64 | SKY130 RV64 |
|---|---|---|---|---|---|---|---|
| 2026-08-28 | `f7b8a974` | `default`: scalar F/D support | 83.4 / 989k / 61.4 | 85.1 / 1363k / 109.0 | 105.6 / 829k / 32.7 | 80.9 / 1138k / 28.3 | 21.1 / 1166k / 111.0 |
| 2026-09-01 | `8272b1d1` | `default`: split `dpu + ieu + feu + lsu` | 159.3 / 988k / 63.4 | 127.8 / 1373k / 102.0 | 213.0 / 976k / 14.3 | 176.9 / 1307k / 24.7 | 30.3 / 1220k / 137.0 |
| 2026-09-09 | `4461e114` | `small`: RVA22S64 + initial VPU | 176.5 / 929k / 45.8 | 161.9 / 1362k / 69.9 | 214.7 / 906k / 8.4 | 187.2 / 1264k / 37.3 | 34.0 / 1184k / 202.0 |
| 2026-10-12 | `b1c67604` | `small`: out-of-order F/D (`FPQ`) | 150.7 / 1229k / 52.8 | 146.3 / 1857k / 70.0 | 172.2 / 1214k / 4.7 | 173.3 / 1747k / 9.2 | 37.1 / 1543k / 226.0 |
| 2026-10-30 | `ea75a432` | `small`: L1D diagonal banks + backend PPA | 173.5 / 1122k / 43.7 | 172.1 / 1373k / 38.5 | 256.5 / 1110k / 4.8 | 256.4 / 1321k / 2.8 | 32.7 / 1127k / 84.6 |
| 2026-11-18 | `347b5593` | `small`: integrated RVV 1.0 (`ELEN=64`) | 170.8 / 1086k / 42.1 | 171.8 / 1332k / 36.5 | 233.6 / 1079k / 4.1 | 233.3 / 1290k / 2.3 | 32.7 / 1083k / 79.8 |
| 2026-11-21 | `ef54215d` | `small`: RVA23S64 (H, Sv39x4, Svnapot) | 173.0 / 1088k / 41.6 | 172.0 / 1330k / 37.5 | 234.4 / 1088k / 4.2 | 232.3 / 1284k / 2.4 | 32.7 / 1084k / 79.9 |
| 2026-11-22 | `dcfe5b1a` | `small`: zero-pragma routability + LVT | 171.1 / 1086k / 42.4 | 172.0 / 1322k / 37.0 | 235.1 / 1086k / 4.1 | 233.3 / 1277k / 2.3 | 32.7 / 1088k / 79.2 |
| 2026-11-22 | `046c9562` | `small`: FE/BE/LSU tuning + L1 prefetchers | 151.0 / 1076k / 39.4 | 142.4 / 1295k / 34.9 | 199.6 / 1079k / 4.1 | 186.3 / 1264k / 2.1 | 32.7 / 1059k / 74.3 |
| 2026-11-23 | `b6714387` | `small`: BE/MEM timing cuts (`+41%` RV64 Fmax) | 220.2 / 1108k / 40.8 | 200.7 / 1338k / 35.9 | 231.3 / 1102k / 4.3 | 228.8 / 1299k / 2.6 | 32.7 / 1088k / 76.5 |
| 2026-11-23 | `b2caaa2a` | `small`: direct dispatch + loop + 8-MSHR | 206.7 / 1151k / 43.1 | 170.0 / 1385k / 38.1 | 230.1 / 1143k / 4.3 | 213.9 / 1335k / 2.3 | 32.7 / 1130k / 79.5 |
| 2026-11-27 | `59cd43b0` | `small`: L2 coherence + 2-cyc CLMUL split | 210.0 / 1151k / 43.9 | 172.0 / 1369k / 38.2 | 230.4 / 1145k / 4.4 | 224.6 / 1326k / 2.3 | 32.7 / 1117k / 79.9 |
| 2026-11-28 | `208295c3` | `small`: multi-hart SMP cluster (`NHARTS=1` bypass) | 213.6 / 1162k / 42.7 | 176.7 / 1377k / 36.9 | 230.6 / 1138k / 4.4 | 210.5 / 1332k / 2.4 | 32.7 / 1118k / 79.5 |

### 6.4 Multi-Config Routed FPGA Implementation (`Vivado 2026.1`)

To complement `small`/`default` ASIC STA with full multi-preset scaling on
current RTL (including RVV 1.0, RVA23S64, DDR3/DDR4 MIG, and Ethernet/CM005),
the table below records routed Vivado implementation results across presets and
boards:

| Board (`Part`) | Preset / XLEN | Rev | Target | SoC LUT (%) | `rapt` Cluster LUT / FF | SoC BRAM36 / URAM / DSP | Routed WNS |
|---|---|---|---:|---:|---:|---:|---:|
| Arty A7-100T (`xc7a100t`) | `chip32-small` / RV32 | `08a4fdba` | 20 MHz | 36,118 (57.0%) | - | 31.5 / 0 / 4 | +1.223 ns |
| Arty A7-100T (`xc7a100t`) | `small` / RV32 | `08a4fdba` | 20 MHz | 57,573 (90.8%) | - | 31.5 / 0 / 13 | +0.884 ns |
| Arty A7-100T (`xc7a100t`) | `chip32-dff` / RV32 | `08a4fdba` | 20 MHz | 60,761 (95.8%) | - | 39.5 / 0 / 13 | +0.892 ns |
| RK-XCKU5P-F (`xcku5p`) | `small` / RV64 | `a14a6712` | 75 MHz | 109,849 (50.6%) | 94,930 / 31,383 | 61 / 0 / 41 | +0.082 ns |
| RK-XCKU5P-F (`xcku5p`) | `small-smp2` *(2-hart, no-V)* / RV64 | `4ee01768` | 75 MHz | 139,553 (64.3%) | 125,582 / 40,991 | 57.5 / 0 / 53 | +0.240 ns |
| RK-XCKU5P-F (`xcku5p`) | `middle` / RV64 | `a14a6712` | 75 MHz | 142,830 (65.8%) | 127,908 / 37,387 | 62.5 / 0 / 41 | +0.084 ns |
| RK-XCKU5P-F (`xcku5p`) | `small-cache` / RV64 | `a14a6712` | 75 MHz | 164,909 (76.0%) | 149,981 / 45,509 | 91 / 8 / 41 | +0.027 ns |
|RK-XCKU5P-F (`xcku5p`)|`default`/RV64|`cf58640f`|50 MHz|182,358 (84.1%)|167,388/55,518|84.5/0/37|+0.084 ns|
|RK-XCKU5P-F (`xcku5p`)|`default`/RV64|`cf58640f`|75 MHz|183,545 (84.6%)|169,486/55,738|80/0/37|+0.195 ns|
| RK-XCKU5P-F (`xcku5p`) | `middle-cache` / RV64 | `a14a6712` | 75 MHz | 194,040 (89.4%) | 178,995 / 48,345 | 92.5 / 8 / 41 | +0.003 ns |
| RK-XCKU5P-F (`xcku5p`) | `small-smp2` *(2-hart RVA23+Eth)* / RV64 | `a9069d08` | 50 MHz | 206,946 (95.4%) | 192,063 / 62,402 | 66 / 0 / 79 | +0.084 ns |
|MLK-CU08-KU15P (`xcku15p`)|`default`/RV64|`cf58640f`|50 MHz|190,326 (36.4%)|167,680/55,737|123/4/37|+0.016 ns|
| MLK-CU08-KU15P (`xcku15p`) | `default` / RV64 | `590963bf` | 75 MHz | 195,320 (37.4%) | 173,654 / 53,743 | 98 / 6 / 41 | +0.006 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-w3` / RV64 | `4476652a` | 50 MHz | 221,628 (42.4%) | - | 99.5 / 6 / 41 | +0.016 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-smp2` *(2-hart, no-V)* / RV64 | `1d26af6e` | 50 MHz | 267,904 (51.3%) | 248,825 / 77,549 | 112.5 / 0 / 53 | +0.122 ns |
|MLK-CU08-KU15P (`xcku15p`)|`default-w4`/RV64|`cf58640f`|50 MHz|287,163 (54.9%)|264,367/69,447|129/4/37|+0.016 ns|
|MLK-CU08-KU15P (`xcku15p`)|`default-w4-l2`/RV64|`cf58640f`|50 MHz|312,131 (59.7%)|289,303/84,479|139/20/37|+0.003 ns|
| MLK-CU08-KU15P (`xcku15p`) | `default-smp2` *(2-hart RVA23)* / RV64 | `208295c3` | 50 MHz | 343,739 (65.8%) | 322,727 / 102,675 | 155.5 / 4 / 79 | +0.012 ns |
| MLK-CU08-KU15P (`xcku15p`) | `middle-smp4` *(4-hart, no-V)* / RV64 | `a9069d08` | 50 MHz | 380,741 (72.8%) | 361,720 / 100,933 | 77.5 / 0 / 103 | +0.045 ns |

In multi-hart SMP builds (`NHARTS >= 2`), `rapt_coherence_hub` adds `1,004-1,435`
CLB LUTs (`201-246` FFs, 0 BRAM) for 2 harts and `2,311` CLB LUTs (`294` FFs,
0 BRAM, `0.44%` of `xcku15p`) for 4 harts, keeping cluster area nearly linear
in `NHARTS`.

### 6.5 Guest OS Footprint, SSH Interactivity & Microbenchmark Comparison (KU15P @ 50 MHz)

Controlled hardware measurements across five mainline RISC-V operating systems on
the identical MLK-CU08-KU15P `rv64-default-w4` SoC (50 MHz, 4-wide OoO, no L2,
`rapt_native_io_soc` + `VirtIO-Net`):

| Guest OS (`riscv64`) | Init & Userspace | Idle RAM | `PID 1` / `sshd` RSS | Cold SSH | Warm SSH (`ControlMaster`) | `fork+exec` (`/bin/true`) | CoreMark (`CM/MHz` / IPC) | `memprobe` L1D / 1 MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **Alpine 3.24.4** | `OpenRC` + `musl` + `BusyBox` | **13.5 MiB** | **0.88 / 3.43 MiB** | **16.46 s** | **1.12 s** | **294.5 ms** | 2.90 / 0.932 | 4.09 / 40.26 cyc |
| **NetBSD 11.1** | `rc.d` + BSD `libc` (`ash`) | **23.3 MiB** | ~1.0 / ~4.2 MiB | **18.97 s** | 2.66 s | 842.5 ms | **3.18 / 1.086** | **3.11 / 36.03 cyc** |
| **FreeBSD 15.0-RELEASE** | `rc.d` + BSD `libc` (LLVM 19) | 51.9 MiB | 1.04 / 5.31 MiB | 35.82 s | 4.28 s | 826.4 ms | 1.74 / 0.736 | 3.89 / 39.80 cyc |
| **Debian 13 (`20261123`)** | `systemd 257` + `glibc 2.41` | 58.7 MiB | 11.92 / 6.45 MiB | 80.70 s | **2.47 s** | **509.1 ms** | 2.89 / 0.928 | 4.04 / 40.89 cyc |
| **Ubuntu 26.10** | `systemd` + `glibc 2.42` + `uutils` | 70.9 MiB | 13.40 / 6.42 MiB | 93.19 s | 6.25 s | 3,178.4 ms | 2.82 / 0.909 | 4.10 / 41.00 cyc |

- **Cold SSH (`16.5 s` on Alpine vs `80.7-93.2 s` on Debian/Ubuntu)**: OpenSSH 10
  executes separate `sshd-session` and `sshd-auth` helpers per login. On `glibc` +
  `systemd` distributions, loading 12-22 shared libraries (`libcrypto`, `libkrb5`,
  `libpam`, `libselinux`, `libwtmpdb`) and `pam_systemd` session registration
  dominates 50 MHz cold logins, whereas Alpine (`musl` + BusyBox, no PAM) and
  NetBSD finish **4.9-5.7x faster**.
- **Warm SSH & `fork+exec` (`295 ms` on Alpine and `509 ms` on Debian vs `3,178 ms`
  on Ubuntu 26.10)**: Ubuntu 26.10 replaces GNU coreutils with ~11 MiB Rust `uutils`
  PIE binaries, penalizing every shell command spawn on small-cache 50 MHz cores;
  Debian 13's C GNU coreutils is **6.2x faster** and Alpine's cache-hot BusyBox is
  **10.8x faster** (`1.12 s` warm SSH round-trip).
- **Microbenchmark noise**: All five OSes report identical hardware L1D hit/miss
  timings (`16 / 73-74` cycles) and `fence` overhead (`20` cycles); NetBSD 11.1
  (18 total processes) and Alpine 3.24 (`13.5 MiB` used RAM) exhibit the lowest
  background OS scheduler and TLB/I-cache perturbation (`3.11-4.09` cycles/load on
  1-16 KiB L1D pointer chasing).

---

## 7. Reproducing These Results (Integrated Repo Tooling)

```bash
# 0. Verify config mapping, TMA, SPEC discovery, and reporting unit tests
make -C sim/gsim test

# 1. CoreMark + Embench-IoT across 6 presets
make -C sim/gsim embench-sweep EVAL_OUTDIR=<EVAL_OUT>/presets-embench-rv64 \
    EVAL_PRESETS="default,default-w3,default-w4,default-cache,default-w4-cache,default-l2"

# 2. Full SPEC CPU 2017 (23/23) or CPU 2026 (49/52) @ 50M instructions
cp sim/gsim/spec_configs/raptor-cpu2017-rv64.cfg <SPEC_ROOT>/config/
make -C sim/gsim spec-eval SPEC_ROOT=<SPEC_ROOT> \
    EVAL_OUTDIR=<EVAL_OUT>/gem5-2017-50m-default-w4-cache PRESET=default-w4-cache

# 3. High-precision 50M-ROI kmax=6 NEMU SimPoint + RTL Verilator replay
make -C sim XLEN=64 RAPT_CONFIG=default SIM_MEM_PROFILE=large -j16
make -C sim/gsim spec-simpoint SPEC_ROOT=<SPEC_ROOT> \
    EVAL_OUTDIR=<EVAL_OUT>/simpoint50m-2017-rv64 \
    NEMU_BIN=<NEMU_SAMPLING_BIN> FW_PAYLOAD=<FW_PAYLOAD> \
    INITRAMFS=<INITRAMFS> RTL_MODEL=sim/build/default-pmem2g/riscv64-npc-sim \
    SIMPOINT_ARGS="--benches 519.lbm_r,557.xz_r --length 50000000 --interval 500000 --warmup 500000 --kmax 6"

# 4. Aggregate multi-preset gem5 TMA, estimated SPECrate2017/GHz, and RTL PMU TMA
make -C sim/gsim perf-report EVAL_ROOT=<EVAL_OUT> \
    EVAL_PRESETS="default,default-w3,default-w4,default-cache,default-w4-cache,default-l2"

# 5. Whole-cluster Open-PDK STA (ASAP7 / NanGate45 / SKY130HD) and module PPA
make sta RAPT_CONFIG=small STA_PLATFORM=asap7 CLK_FREQ_MHZ=50
make sta RAPT_CONFIG=small STA_PLATFORM=nangate45 CLK_FREQ_MHZ=25 VFLAGS="-DRAPT_RV64"
make sta RAPT_CONFIG=small STA_PLATFORM=sky130hd CLK_FREQ_MHZ=25 VFLAGS="-DRAPT_RV64"
make -C synth ppa-all-pdks MODULE=core RAPT_CONFIG=default CLK_FREQ_MHZ=100 SRAM_MODE=macro
```
