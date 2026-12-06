---
title: Performance Evaluation
permalink: /performance.html
---

# Current Performance Evaluation

Each table identifies its evaluation engine and revision. The RTL simulation
and live FPGA results include `8772e5378`, and the six-preset gem5 O3 sweep uses
`046c95621`. For the current implementation, see the [core overview](./README.md).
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

### 4.4 Real RTL Simulation (`8772e5378`: Bare-metal, Linux Sim, and SPEC SimPoint)

Measured directly on Verilator RTL (`8772e5378`: user/kernel BPU index isolation,
RV64 `Zkn` scalar crypto, pipelined 128-bit RowSimd RVV execution, widened
L1D/MMU/L2/DDR4 paths and Radix-4 `div/sqrt`, Sv39 Channel-B Hit-Under-Miss
dual-issued loads, PTE walk cache, and selective `SFENCE.VMA`) for bare-metal
(`abstract-machine` / `embench-baremetal`) and NEMU Linux 6.18.51 checkpoints
(`sim/gsim/linux_sim_bench.py`, `sim/gsim/spec_simpoint.py`):

| Environment | Preset / XLEN | DMIPS/MHz | CM/MHz | Embench-IoT (vs KU5P) | RTL SPECrate 2006/2017/2026 (INT/FP / GHz) |
|---|---|---:|---:|---:|---:|
| Bare-metal sim | `default` / RV32 | 2.04-2.62 | 5.9603 | 2.1841x *(19/19)* | - |
| Bare-metal sim | `default` / RV64 | 2.21-2.90 | 5.7562 | 2.2329x *(19/19)* | - |
| Bare-metal sim | `default-w4` / RV64 | 2.97-3.91 | 7.3031 | 3.1095x *(19/19)* | - |
| Linux sim | `default` / RV32 | 2.03-2.66 | 4.9597 | 1.9114x *(19/19)* | - |
| Linux sim | `default` / RV64 | 2.54-3.38 | 3.7205 | 2.1333x *(19/19)* | 5.60/4.68, 0.71/0.63, 0.29/0.34 |
| Linux sim | `default-w4` / RV64 | 3.57-4.85 | 4.5578 | 2.8790x *(19/19)* | 6.47/5.48, 0.85/0.76, 0.38/0.40 |

Compared to `cf58640f3`, `8772e5378` delivers substantial gains across every
bare-metal and Linux suite (`289/289` runs passing):
- **Bare-metal**: `DMIPS/MHz` rises `+11%` to `+21%` (reaching **`2.97-3.91`** on
  `default-w4`), CoreMark rises to **`5.9603` / `5.7562` / `7.3031`** (`+1.7%` /
  `+2.1%` / `+4.0%`), and Embench-IoT reaches **`2.1841x` / `2.2329x` / `3.1095x`**
  (`+8.5%` / `+9.0%` / **`+14.8%`**).
- **Linux microbenchmarks**: `DMIPS/MHz` jumps `+54%` to **`+105%`** (`1.56-2.15
  -> 2.54-3.38` on `default/RV64`, `1.74-2.44 -> 3.57-4.85` on `default-w4/RV64`),
  Linux CoreMark rises `+11.5%` / `+8.3%` / **`+14.3%`**, and Linux Embench-IoT
  climbs **`+25.1%` / `+23.5%` / `+36.2%`** (`2.8790x` on `default-w4`).
- **100%-weight Linux SimPoint `SPECrate` (`default` / `default-w4`)**:
  - **SPEC CPU 2006 (`29/29`)**: Geomean IPC **`0.9089` / `1.0586`**, `SPECrate`
    **`5.60/4.68` / `6.47/5.48` / GHz** (`+35.0%/+43.8%` and `+41.1%/+54.4%` vs
    `cf58640f3`).
  - **SPEC CPU 2017 (`23/23`)**: Geomean IPC **`0.9527` / `1.1428`** (INT `0.9113`
    / `1.0946`, FP `0.9858` / `1.1813`), `SPECrate` **`0.71/0.63` / `0.85/0.76`
    / GHz** (`+44.0%/+38.7%` and `+55.0%/+47.0%`).
  - **SPEC CPU 2026 (`21/26` scored, `25/26` SimPoint IPC)**: Geomean IPC
    **`1.1083` / `1.3932`** (INT **`1.1956` / `1.5658`**, FP `1.0208` / `1.2276`),
    `SPECrate` **`0.29/0.34` / `0.38/0.40` / GHz** (`+19.6%/+43.4%` and
    `+23.6%/+53.1%`).

#### 4.4.1 SPEC CPU 2006 v1.2 Full 29/29 Real-RTL SimPoint & `SPECrate2006` Breakdown

All 29 SPEC CPU 2006 v1.2 benchmarks (`sim/gsim/spec_configs/raptor-cpu2006-rv64.cfg`,
`-O2 -march=rv64gc -mabi=lp64d -static`) pass real-RTL Verilator 5.054 Linux SimPoint replay
(`5M` ROI, `250K` interval + `250K` warmup, `kmax=2`, `58/58` SimPoints at `100%` weight coverage)
at `8772e5378` on both `default` and `default-w4`. Dynamic `ref` instruction counts execute every
`speccmds.cmd` invocation under `qemu-system-riscv64 -plugin insn_count.so` (minus the
`1.513B`-instruction empty-boot baseline):

| Benchmark | Suite | `reftime` [s] | RV64 `ref` Insts [$10^9$] | RTL `default` IPC | RTL `default-w4` IPC | `default` / GHz | `default-w4` / GHz |
|---|---|---:|---:|---:|---:|---:|---:|
| `400.perlbench` | INT | 9,770 | 2,607.64 | 0.7003 | 0.7965 | 2.624 | 2.984 |
| `401.bzip2` | INT | 9,650 | 3,058.61 | 0.6786 | 0.7482 | 2.141 | 2.361 |
| `403.gcc` | INT | 8,050 | 1,238.72 | 1.4301 | 1.9762 | 9.294 | 12.843 |
| `429.mcf` | INT | 9,120 | 293.85 | 0.9696 | 1.1648 | 30.093 | 36.150 |
| `445.gobmk` | INT | 10,490 | 2,050.32 | 0.8270 | 0.8681 | 4.231 | 4.442 |
| `456.hmmer` | INT | 9,330 | 3,740.92 | 0.9000 | 1.0211 | 2.245 | 2.547 |
| `458.sjeng` | INT | 12,100 | 2,953.26 | 0.8019 | 0.8942 | 3.286 | 3.664 |
| `462.libquantum` | INT | 20,720 | 2,152.40 | 1.1936 | 1.2397 | 11.490 | 11.934 |
| `464.h264ref` | INT | 22,130 | 5,685.21 | 0.8306 | 0.9445 | 3.233 | 3.676 |
| `471.omnetpp` | INT | 6,250 | 652.81 | 1.0715 | 1.2998 | 10.259 | 12.444 |
| `473.astar` | INT | 7,020 | 996.86 | 0.8575 | 0.9545 | 6.039 | 6.722 |
| `483.xalancbmk` | INT | 6,900 | 992.66 | 1.2013 | 1.5527 | 8.350 | 10.793 |
| `410.bwaves` | FP | 13,590 | 1,603.36 | 0.7223 | 0.7943 | 6.122 | 6.732 |
| `416.gamess` | FP | 19,580 | 6,915.70 | 0.8047 | 0.8978 | 2.278 | 2.542 |
| `433.milc` | FP | 9,180 | 972.10 | 0.7424 | 0.8271 | 7.011 | 7.811 |
| `434.zeusmp` | FP | 9,100 | 1,537.95 | 0.6044 | 0.6440 | 3.576 | 3.810 |
| `435.gromacs` | FP | 7,140 | 1,369.05 | 1.2376 | 1.4380 | 6.454 | 7.500 |
| `436.cactusADM` | FP | 11,950 | 2,911.09 | 1.1351 | 1.3828 | 4.660 | 5.676 |
| `437.leslie3d` | FP | 9,400 | 1,864.82 | 0.7939 | 0.8761 | 4.002 | 4.416 |
| `444.namd` | FP | 8,020 | 1,757.78 | 1.3791 | 1.8019 | 6.292 | 8.221 |
| `447.dealII` | FP | 11,440 | 2,446.32 | 0.8903 | 1.0562 | 4.164 | 4.939 |
| `450.soplex` | FP | 8,340 | 783.89 | 0.9198 | 1.0859 | 9.786 | 11.553 |
| `453.povray` | FP | 5,320 | 1,127.04 | 0.9348 | 1.0344 | 4.412 | 4.883 |
| `454.calculix` | FP | 8,250 | 6,136.81 | 1.0209 | 1.2206 | 1.372 | 1.641 |
| `459.GemsFDTD` | FP | 10,610 | 1,655.61 | 0.8447 | 0.9870 | 5.413 | 6.325 |
| `465.tonto` | FP | 9,840 | 2,448.03 | 0.9798 | 1.1466 | 3.938 | 4.609 |
| `470.lbm` | FP | 13,740 | 883.39 | 0.7290 | 0.7939 | 11.339 | 12.348 |
| `481.wrf` | FP | 11,170 | 3,071.43 | 1.0922 | 1.2591 | 3.972 | 4.579 |
| `482.sphinx3` | FP | 19,490 | 3,506.35 | 0.7049 | 1.0898 | 3.918 | 6.058 |
| **Geomean ALL (29)** | | | | **0.9089** | **1.0586** *(+16.5%)* | **5.038** | **5.868** |
| **Geomean INT (12)** | | | | **0.9322** | **1.0776** *(+15.6%)* | **5.596** | **6.469** |
| **Geomean FP (17)** | | | | **0.8929** | **1.0454** *(+17.1%)* | **4.678** | **5.477** |

### 4.5 Live FPGA Hardware Linux (50 MHz Core, 333 MHz DDR4 UI)

Measured directly on KU5P and KU15P boards running Ubuntu 26.10 RVA23 Linux in DDR4 RAM `tmpfs`
at `8772e5378` (Dhrystone 200k strict/standard, 2000-iteration official CoreMark -- `4.3482` /
`5.5538` CM/MHz at 3000-iteration `>10 s` validation, `5.6045` CM/MHz and `2.2868x` Embench-IoT
on `default-w4-l2` -- 19/19 Embench-IoT, Geekbench 5.4.1, and all `78/78` SPEC CPU 2006/2017/2026
`test` workloads on both boards, retiring `9.21T` instructions with `156/156` `rc=0`):

| Board | Preset / XLEN | DMIPS/MHz | CoreMark/MHz | Embench-IoT (vs KU5P) | SPECrate 2006/2017/2026 (INT/FP / GHz) |
|---|---|---:|---:|---:|---:|
|KU5P|`default`/RV64|2.46-3.38|4.3451|1.4811x *(19/19)*|3.70/2.76, 0.61/0.35, 0.19/0.20|
|KU15P|`default-w4`/RV64|3.37-4.96|5.5510|1.9654x *(19/19)*|4.16/3.10, 0.72/0.40, 0.22/0.23|

Live Ubuntu 26.10 (RVA23) SPEC CPU 2006, 2017, and 2026 `test` hardware runs on real DDR4
(no L2 cache; `156/156` `rc=0` across all `78` workloads on both boards):
- **KU5P SPEC CPU 2006 `test` (`default / RV64`, `8772e5378`)**: **29/29** workloads (`100% rc=0`),
  **549.54B instructions** / 950.21B cycles over 5.28h (down from 6.05h at `cf58640f3`), geomean
  IPC `0.5626` (`+15.1%` vs `cf58640f3` `0.4888`; INT `0.6167` / FP `0.5272`, aggregate IPC
  `0.5783`), e.g., `401.bzip2` `0.9933`, `447.dealII` `0.9657`, `456.hmmer` `0.9372`,
  `462.libquantum` `0.9352`, `482.sphinx3` `0.9177` (**`3.70 / 2.76` / GHz**).
- **KU15P SPEC CPU 2006 `test` (`default-w4 / RV64`, `8772e5378`)**: **29/29** workloads (`100%
  rc=0`), **547.70B instructions** / 842.21B cycles over 4.68h (down from 6.11h at `cf58640f3`),
  geomean IPC `0.6318` (`+33.2%` vs `cf58640f3` `0.4743`, `+12.3%` over KU5P `default`; INT
  `0.6929` / FP `0.5919`, aggregate IPC `0.6503`), with five workloads exceeding `1.0 IPC` on
  no-L2 DDR4 (`447.dealII` `1.1672`, `401.bzip2` `1.1069`, `482.sphinx3` `1.0833`,
  `462.libquantum` `1.0745`, `456.hmmer` `1.0451`; **`4.16 / 3.10` / GHz**).
- **KU5P SPEC CPU 2017 `test` (`default / RV64`, `8772e5378`)**: **23/23** workloads (`100% rc=0`),
  **1.343T instructions** / 1.687T cycles over 9.37h (down from 11.03h at `cf58640f3`), geomean
  IPC **`0.6413`** (`+16.0%` vs `cf58640f3` `0.5527`; INT **`0.7812`** / FP `0.5511`, aggregate
  IPC `0.7960`), with three workloads exceeding `1.0 IPC` (`525.x264_r` `1.4182`, `541.leela_r`
  `1.0743`, `548.exchange2_r` `1.0007`; **`0.61 / 0.35` / GHz**, `+15.3% / +16.6%` over
  `cf58640f3` `0.53 / 0.30`).
- **KU15P SPEC CPU 2017 `test` (`default-w4 / RV64`, `8772e5378`)**: **23/23** workloads (`100%
  rc=0`), **1.342T instructions** / 1.419T cycles over 7.88h (down from 10.72h at `cf58640f3` and
  24.7h prior), geomean IPC **`0.7372`** (`+31.1%` vs `cf58640f3` `0.5622`; INT **`0.9224`** / FP
  `0.6204`, aggregate IPC **`0.9459`**), with five workloads exceeding `1.0 IPC` (`525.x264_r`
  `1.9561`, `541.leela_r` `1.2799`, `548.exchange2_r` `1.1926`, `538.imagick_r` `1.0658`,
  `557.xz_r` `1.0476`; **`0.72 / 0.40` / GHz**, `+34.6% / +28.6%` over `cf58640f3` `0.53 / 0.31`).
- **KU5P SPEC CPU 2026 `test` (`default / RV64`, `8772e5378`)**: **26/26** workloads (`100% rc=0`),
  **2.711T instructions** / 2.647T cycles over 14.70h (down from 18.06h at `cf58640f3`), geomean
  IPC **`0.6960`** (`+19.9%` vs `cf58640f3` `0.5804`; INT **`0.7682`** / FP `0.6367`, aggregate
  IPC **`1.0244`**), with four workloads exceeding `1.0 IPC` (`706.stockfish_r` `1.4307`,
  `772.marian_r` `1.3354`, `707.ntest_r` `1.0809`, `777.zstd_r` `1.0279`; **`0.19 / 0.20` / GHz**,
  `+19.8% / +17.8%` over `cf58640f3` `0.16 / 0.17`).
- **KU15P SPEC CPU 2026 `test` (`default-w4 / RV64`, `8772e5378`)**: **26/26** workloads (`100%
  rc=0`), **2.711T instructions** / 2.168T cycles over 12.04h (down from 18.26h at `cf58640f3`),
  geomean IPC **`0.8008`** (**`+40.3%`** vs `cf58640f3` `0.5708`, `+15.1%` over KU5P `default`;
  INT **`0.9031`** / FP `0.7168`, aggregate IPC **`1.2507`**), with seven workloads exceeding
  `1.0 IPC` (`706.stockfish_r` `1.9918`, `772.marian_r` `1.7696`, `707.ntest_r` `1.3535`,
  `777.zstd_r` `1.2227`, `729.abc_r` `1.1809`, `750.sealcrypto_r` `1.1427`, `766.femflow_r`
  `1.0145`; **`0.22 / 0.23` / GHz**, `+39.2% / +36.4%` over `cf58640f3` `0.16 / 0.17`).

#### 4.5.1 Dual-Board Geekbench 5.4.1 Preview (`8772e5378`, Ubuntu 26.10, 50 MHz)

Full 42-workload (`21` Single-Core + `21` Multi-Core, 1 warmup + 4 timed iterations each,
staged in RAM `tmpfs`) **Geekbench 5.4.1 Preview** CPU runs on commit `8772e5378` across
both FPGA platforms (`50 MHz` core, `1` hart):

| Board | Preset / Cache | SC / MC | Est. (`~ / GHz`) | Runtime | vs `9fa3c7046` |
|---|---|---:|---:|---:|---:|
| KU5P | `default`/RV64 (no L2) | **3 / 3** | `~3.07/3.02` (`~61/GHz`) | 9.17 h | **+67.7% / +64.0%** |
| KU15P | `default-w4-l2`/RV64 (512K L2) | **4 / 4** | `~3.56/3.48` (`~71/GHz`) | 9.25 h | **+55.7% / +54.1%** |

- **User/kernel BPU isolation, RowSimd RVV & memory/divsqrt gains**: Compared to `9fa3c7046`
  (`2 / 2` on both boards), `8772e5378` raises KU5P `default` to **`3 / 3`** (`+98.5%` Integer /
  `+50.7%` FP / `+19.5%` Crypto SC geomeans; `+84.5%` over the initial KU15P `default-w4`
  baseline) and doubles KU15P `default-w4-l2` to **`4 / 4`** (`+80.8%` Integer / `+37.4%` FP /
  `+60.2%` Crypto SC geomeans; **`2.03x` SC / `2.04x` MC** over initial `default-w4`, and
  `+10.1%` SC / `+10.8%` MC geomean, `+16.8%` / `+18.4%` median over KU5P `default`).
- **Representative Single-Core sub-workload rates (`KU5P default` -> `KU15P default-w4-l2`,
  speedup vs `9fa3c7046`)**: `Text Rendering` `840.5 B/s -> 1.16 KB/s` (score `3 -> 4`,
  **`4.73x / 4.05x`**), `PDF Rendering` `192.8 -> 236.1 Kpixels/s` (score `4`, **`3.95x / 2.84x`**),
  `Ray Tracing` `2.55 -> 3.09 Kpixels/s` (score `3 -> 4`, **`2.54x / 2.26x`**), `HTML5`
  `1.55 -> 2.80 KElements/s` (score `1 -> 2`, **`2.01x / 2.35x`**), `SQLite` `809.3 rows/s ->
  1.23 Krows/s` (score `3 -> 4`, **`1.76x / 1.80x`**), `Image Compression` `103.7 -> 164.7
  Kpixels/s` (score `2 -> 3`, **`1.71x / 1.78x`**), `HDR` `95.6 -> 118.0 Kpixels/s` (score
  `7 -> 9`, **`1.77x / 1.71x`**), `AES-XTS` `745.6 KB/s -> 1.06 MB/s` (**`1.19x / 1.60x`**),
  and `Clang` `28.8 -> 30.4 lines/s` (score `4`, **`1.66x / 1.29x`**).

### 4.6 Rich-OS Linux Benchmarks (`byte-unixbench` v6.0.1 & `sysio`, KU15P @ 50 MHz)

To evaluate full operating-system efficiency beyond compute loops (VFS, page cache, TCP/UDP networking, memory bandwidth/latency, pipes, syscalls, and virtual-memory faults), [`app/benchmarks/unixbench/`](../app/benchmarks/unixbench/README.md) integrates pinned upstream `kdlucas/byte-unixbench` v6.0.1 and [`app/benchmarks/sysio/`](../app/benchmarks/sysio/README.md) provides a zero-dependency POSIX memory, storage, networking, and kernel IPC suite. All throughput and index metrics are normalized per GHz and per core cycle so the 50 MHz KU15P FPGA (`default-w4-l2`, 16 KiB L1I/L1D + 512 KiB L2, Ubuntu 26.10 RVA23, Linux 7.3.5) can be compared directly against idle single-core measurements on commercial ASIC peers (full tables and 12-sub-test breakdowns are maintained in [`app/benchmarks/README.md`](../app/benchmarks/README.md)):

| Platform (Single Idle Core) | ISA / Clock | UnixBench Raw | **UnixBench / GHz** | **SysIO / GHz** (`mem / io / net / os`) | L1D / L2 / 16M (`cyc`) | `getpid` (`cyc`) | STREAM Triad (`MiB/s/GHz`) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Raptor `default-w4-l2` (KU15P FPGA)** | RV64GCV @ 0.050 GHz | **8.6** | **172.0** *(233.7 ex-Shell-NFS)* | **57.5** (`102.7 / 69.1 / 45.4 / 33.9`) | **4.18 / 13.38 / 65.5** | **328.2** | 983.0 *(1.03 B/cyc)* |
| **SpacemiT X100** (K3 big core, measured) | RV64GCVH @ 2.400 GHz | 627.7 | 261.5 *(292.4 ex-Shell)* | 119.7 (`184.6 / 158.8 / 119.4 / 58.6`) | 4.01 / 23.53 / 356.8 | 563.8 | 3,892.1 *(4.08 B/cyc)* |
| **ARM Cortex-X925** (big core, measured) | ARMv9.2 @ 3.900 GHz | 2,449.7 | 628.1 *(600.3 ex-Shell)* | 316.0 (`757.1 / 382.8 / 312.2 / 110.2`) | 4.02 / 5.01 / 20.3 | 401.6 | 17,384.3 *(18.2 B/cyc)* |
| **AMD EPYC 9255** (Zen 5, measured) | x86_64 @ 4.317 GHz | 3,150.0 | 729.7 *(733.9 ex-Shell)* | 329.8 (`588.4 / 488.3 / 286.7 / 143.6`) | 5.00 / 14.98 / 60.2 | 214.5 | 21,100.9 *(22.1 B/cyc)* |

- **Per-GHz highlights on KU15P `default-w4-l2`**: Raptor achieves **`286.0 / GHz`** on UnixBench System Call Overhead (`+46.4%` over SpacemiT X100 `195.3 / GHz` and `92%` of Cortex-X925 `310.3 / GHz`), **`324.0 / GHz`** on Pipe Throughput (`+26.8%` over X100), **`422.0 / GHz`** on File Copy 256B (`+16.3%` over X100), **`186.0 / GHz`** on Execl Throughput (`99.2%` of X100), **`4.18 / 13.38`-cycle** L1D/L2 pointer-chase latency, and **`328.2`-cycle** `getpid()` latency (faster per cycle than both SpacemiT X100 `563.8` and Cortex-X925 `401.6`). Excluding the two NFSv3-rootfs-bound `Shell Scripts` sub-tests, Raptor's 10-test UnixBench geomean reaches **`233.7 Index / GHz`** (`79.9%` of SpacemiT X100's `292.4 / GHz`).
- **Physical board I/O (`50 MHz`)**: Over physical 1GbE (`eth0`), `sysio` measures **`30.30 Mbps`** board RX (`606.0 Mbps/GHz`, `13.20 cyc/B`), **`25.92 Mbps`** board TX (`518.4 Mbps/GHz`, `15.43 cyc/B`), **`773.4 trans/s`** 64B TCP RR (`1.29 ms` RTT), and **`8,933 pps`** 1400B UDP (`100 Mbps` wire rate). Over `NFSv3 --fsync`, sequential 64 KiB read/write reach `22.75 / 1.55 MiB/s` and random 4 KiB read/write reach `5,507 / 2,421 IOPS`.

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
| **Raptor `default`** | **RV64 OoO** | **2** | **5.76** *(RTL)* | **~0.77** *(10/10 est.)* | **~0.48** *(13/13 est.)* | 2W, 32 ROB, 16K L1+PF, 512 BTB |
| **Raptor `default-l2`** | **RV64 OoO** | **2** | **5.19** *(gem5)* | **~0.72** *(10/10 est.)* | **~0.50** *(13/13 est.)* | 2W, 32 ROB, 16K L1+PF, 512K L2 |
| **Raptor `default-cache`** | **RV64 OoO** | **2** | **5.39** *(gem5)* | **~0.79** *(10/10 est.)* | **~0.57** *(13/13 est.)* | 2W, 32 ROB, 128K L1+PF |
| **Raptor `default-w3`** | **RV64 OoO** | **3** | **6.16** *(gem5)* | **~0.86** *(10/10 est.)* | **~0.52** *(13/13 est.)* | 3W, 64 ROB, 16K L1+PF, 512 BTB |
| **Raptor `default-w4`** | **RV64 OoO** | **4** | **7.30** *(RTL)* | **~0.88** *(10/10 est.)* | **~0.53** *(13/13 est.)* | 4W, 64 ROB, 16K L1+PF, 512 BTB |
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
|RK-XCKU5P-F (`xcku5p`)|`default`/RV64|`8772e537`|50 MHz|201,830 (93.0%)|187,421/59,288|90.5/0/37|+0.084 ns|
|RK-XCKU5P-F (`xcku5p`)|`default`/RV64|`8772e537`|75 MHz|208,013 (95.9%)|193,911/59,439|86/0/37|+0.000 ns|
| RK-XCKU5P-F (`xcku5p`) | `middle-cache` / RV64 | `a14a6712` | 75 MHz | 194,040 (89.4%) | 178,995 / 48,345 | 92.5 / 8 / 41 | +0.003 ns |
| RK-XCKU5P-F (`xcku5p`) | `small-smp2` *(2-hart RVA23+Eth)* / RV64 | `a9069d08` | 50 MHz | 206,946 (95.4%) | 192,063 / 62,402 | 66 / 0 / 79 | +0.084 ns |
|MLK-CU08-KU15P (`xcku15p`)|`default`/RV64|`8772e537`|50 MHz|214,638 (41.1%)|191,721/59,319|129/4/37|+0.012 ns|
|MLK-CU08-KU15P (`xcku15p`)|`default`/RV64|`8772e537`|75 MHz|216,854 (41.5%)|193,818/59,665|129/4/37|+0.003 ns|
| MLK-CU08-KU15P (`xcku15p`) | `default-w3` / RV64 | `4476652a` | 50 MHz | 221,628 (42.4%) | - | 99.5 / 6 / 41 | +0.016 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-smp2` *(2-hart, no-V)* / RV64 | `1d26af6e` | 50 MHz | 267,904 (51.3%) | 248,825 / 77,549 | 112.5 / 0 / 53 | +0.122 ns |
|MLK-CU08-KU15P (`xcku15p`)|`default-w4`/RV64|`8772e537`|50 MHz|304,962 (58.3%)|282,021/72,224|129/4/37|+0.000 ns|
|MLK-CU08-KU15P (`xcku15p`)|`default-w4-l2`/RV64|`8772e537`|50 MHz|330,026 (63.1%)|306,966/87,460|139/20/37|+0.020 ns|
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
