---
title: Performance Evaluation
permalink: /performance.html
---

# Current Performance Evaluation

This living document records performance evaluation results for the **current
Raptor RTL (`b2caaa2ad`: direct prefix dispatch, 32-entry ITT + loop predictor,
8-MSHR L1D on `default-w4` [4 on `default`], dual-AGU, L1I FDIP, 3-ALU on
`default-w4`, 75 MHz KU5P timing cuts) and aligned gem5 O3 performance model
(`046c95621` 6-preset sweep)**. Historical commit-by-commit logs live in
[Performance Iterations](./perf-iterations.md); this page is updated in place
as the microarchitecture evolves.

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

### 4.4 Real RTL Simulation (`b2caaa2ad`: Bare-metal, Linux Sim, and SPEC SimPoint)

Measured directly on Verilator RTL (`b2caaa2ad`: direct dispatch, loop predictor,
8-MSHR L1D on `default-w4` [4 on `default`], dual-AGU, L1I FDIP, and backend/memory
timing cuts closing 75 MHz on KU5P) for bare-metal (`abstract-machine` /
`embench-baremetal`) and NEMU Linux 6.18.51 checkpoints (`sim/gsim/linux_sim_bench.py`,
`sim/gsim/spec_simpoint.py`):

| Environment | Preset / XLEN | DMIPS/MHz | CM/MHz | Embench-IoT (vs KU5P) | RTL SPECrate 2006/2017/2026 (INT/FP / GHz) |
|---|---|---:|---:|---:|---:|
| Bare-metal sim | `default` / RV32 | **1.82-2.29** | **5.8889** | **2.0069x** *(19/19)* | - |
| Bare-metal sim | `default` / RV64 | **1.99-2.55** | **5.6685** | **2.0362x** *(19/19)* | - |
| Bare-metal sim | `default-w4` / RV64 | **2.46-3.31** | **7.1016** | **2.6969x** *(19/19)* | - |
| Linux sim | `default` / RV32 | **1.29-1.62** | **4.3148** | **1.4714x** *(19/19)* | - |
| Linux sim | `default` / RV64 | **1.52-2.15** | **3.3654** | **1.6573x** *(19/19)* | **4.01/3.11**, **0.54/0.44**, **0.24/0.23** |
| Linux sim | `default-w4` / RV64 | **1.66-2.43** | **3.8553** | **1.9116x** *(19/19)* | **4.37/3.38**, **0.58/0.46**, **0.29/0.24** |

Compared to `046c95621`, `default-w4` improves across bare-metal CoreMark (`7.0576 -> 7.1016`),
bare-metal Embench-IoT (`2.6607x -> 2.6969x`, +1.4%), Linux-sim Dhrystone (`1.64-2.41 -> 1.66-2.43`),
Linux-sim CoreMark (`3.7935 -> 3.8553`, +1.6%), and Linux-sim Embench-IoT (`1.8387x -> 1.9116x`,
+4.0%), while `default` preserves `0.54 / 0.44` SPECrate2017 alongside 75 MHz KU5P timing closure.
Suite coverage in Linux-sim `SPECrate`: **29/29** on SPEC CPU 2006 (`12/12` INT, `17/17` FP;
`100%` SimPoint weight coverage), `22/23` on SPEC CPU 2017 (`9/10` INT, `13/13` FP), and `21/26`
scored (`13/14` INT, `8/12` FP; `25/26` SimPoint IPC `0.844` / `0.956`) on SPEC CPU 2026.

#### 4.4.1 SPEC CPU 2006 v1.2 Full 29/29 Real-RTL SimPoint & `SPECrate2006` Breakdown

All 29 SPEC CPU 2006 v1.2 benchmarks (`sim/gsim/spec_configs/raptor-cpu2006-rv64.cfg`,
`-O2 -march=rv64gc -mabi=lp64d -static`) pass real-RTL Verilator 5.054 Linux SimPoint replay
(`5M` ROI, `250K` interval + `250K` warmup, `kmax=2`, `58/58` SimPoints at `100%` weight coverage)
on both `default` and `default-w4`. Dynamic `ref` instruction counts execute every `speccmds.cmd`
invocation under `qemu-system-riscv64 -plugin insn_count.so` (minus the `1.513B`-instruction
empty-boot baseline):

| Benchmark | Suite | `reftime` [s] | RV64 `ref` Insts [$10^9$] | RTL `default` IPC | RTL `default-w4` IPC | `default` / GHz | `default-w4` / GHz |
|---|---|---:|---:|---:|---:|---:|---:|
| `400.perlbench` | INT | 9,770 | 2,607.64 | 0.5323 | 0.5826 | 1.994 | 2.183 |
| `401.bzip2` | INT | 9,650 | 3,058.61 | 0.4121 | 0.4320 | 1.300 | 1.363 |
| `403.gcc` | INT | 8,050 | 1,238.72 | 1.2809 | 1.6236 | 8.324 | 10.551 |
| `429.mcf` | INT | 9,120 | 293.85 | 0.6436 | 0.7023 | 19.976 | 21.795 |
| `445.gobmk` | INT | 10,490 | 2,050.32 | 0.5954 | 0.6124 | 3.046 | 3.133 |
| `456.hmmer` | INT | 9,330 | 3,740.99 | 0.7007 | 0.7337 | 1.748 | 1.830 |
| `458.sjeng` | INT | 12,100 | 2,953.15 | 0.4189 | 0.4320 | 1.716 | 1.770 |
| `462.libquantum` | INT | 20,720 | 2,152.35 | 1.0335 | 1.0560 | 9.950 | 10.166 |
| `464.h264ref` | INT | 22,130 | 5,685.21 | 0.5476 | 0.5906 | 2.132 | 2.299 |
| `471.omnetpp` | INT | 6,250 | 652.75 | 0.8274 | 0.9477 | 7.922 | 9.074 |
| `473.astar` | INT | 7,020 | 996.78 | 0.5855 | 0.6134 | 4.123 | 4.320 |
| `483.xalancbmk` | INT | 6,900 | 992.56 | 0.9160 | 1.0941 | 6.368 | 7.606 |
| `410.bwaves` | FP | 13,590 | 1,603.36 | 0.4441 | 0.4610 | 3.764 | 3.907 |
| `416.gamess` | FP | 19,580 | 6,915.70 | 0.5828 | 0.6126 | 1.650 | 1.734 |
| `433.milc` | FP | 9,180 | 972.10 | 0.4677 | 0.4876 | 4.416 | 4.605 |
| `434.zeusmp` | FP | 9,100 | 1,537.95 | 0.3936 | 0.4064 | 2.329 | 2.405 |
| `435.gromacs` | FP | 7,140 | 1,369.05 | 0.6849 | 0.7352 | 3.572 | 3.834 |
| `436.cactusADM` | FP | 11,950 | 2,911.09 | 0.8497 | 0.9459 | 3.488 | 3.883 |
| `437.leslie3d` | FP | 9,400 | 1,864.82 | 0.4134 | 0.4290 | 2.084 | 2.162 |
| `444.namd` | FP | 8,020 | 1,757.78 | 0.9939 | 1.1181 | 4.535 | 5.102 |
| `447.dealII` | FP | 11,440 | 2,446.32 | 0.6410 | 0.7207 | 2.998 | 3.370 |
| `450.soplex` | FP | 8,340 | 783.89 | 0.7097 | 0.7568 | 7.551 | 8.052 |
| `453.povray` | FP | 5,320 | 1,127.03 | 0.6344 | 0.6606 | 2.994 | 3.118 |
| `454.calculix` | FP | 8,250 | 6,136.81 | 0.6586 | 0.7015 | 0.885 | 0.943 |
| `459.GemsFDTD` | FP | 10,610 | 1,655.61 | 0.5935 | 0.6556 | 3.804 | 4.201 |
| `465.tonto` | FP | 9,840 | 2,448.03 | 0.6797 | 0.7342 | 2.732 | 2.951 |
| `470.lbm` | FP | 13,740 | 883.31 | 0.3618 | 0.3741 | 5.627 | 5.819 |
| `481.wrf` | FP | 11,170 | 3,071.43 | 0.7012 | 0.7368 | 2.550 | 2.680 |
| `482.sphinx3` | FP | 19,490 | 3,506.22 | 0.6373 | 0.9422 | 3.543 | 5.237 |
| **Geomean ALL (29)** | | | | **0.6235** | **0.6785** *(+8.8%)* | **3.455** | **3.759** |
| **Geomean INT (12)** | | | | **0.6683** | **0.7278** *(+8.9%)* | **4.012** | **4.369** |
| **Geomean FP (17)** | | | | **0.5936** | **0.6457** *(+8.8%)* | **3.110** | **3.383** |

### 4.5 Live FPGA Hardware Linux (50 MHz Core, 333 MHz DDR4 UI)

Measured directly on KU5P and KU15P boards running Linux over NFS (binaries staged in RAM `/tmp`,
200k-iteration Dhrystone strict/standard, 2000-iteration official CoreMark, 19/19 Embench-IoT):

| Board | Preset / XLEN | DMIPS/MHz | CoreMark/MHz | Embench-IoT (vs KU5P) | SPECrate 2006/2017/2026 (INT/FP / GHz) |
|---|---|---:|---:|---:|---:|
| KU5P | `default` / RV64 | **1.34-1.93** | **3.3514** | **1.0477x** *(19/19)* | **1.58/1.43**, **0.21/0.16**, **0.06/0.10** |
| KU15P | `default-w4` / RV64 | **1.46-2.16** | **3.9803** | **1.2319x** *(19/19)* | **1.75/1.46**, **0.23/0.17**, **0.06/0.10** |

Live Ubuntu 26.10 (RVA23) full-workload SPEC CPU 2006, 2017, and 2026 `test` hardware runs on real
DDR4 (no L2 cache) completed across both boards (with KU15P #2 SPEC CPU 2006 at `26/29` `rc=0` and
final 3 workloads finishing):
- **KU5P SPEC CPU 2006 `test` (`default / RV64`)**: **29/29** workloads (`100% rc=0`), **554.1B
  instructions** / 1.576T cycles over 8.75h, geomean IPC `0.2696` (INT `0.2637` / FP `0.2738`,
  aggregate IPC `0.3517`), e.g., `462.libquantum` `0.7977`, `456.hmmer` `0.6848`, `401.bzip2`
  `0.6640`, `447.dealII` `0.5812`, `464.h264ref` `0.4648` (**`1.58 / 1.43` / GHz**).
- **KU15P SPEC CPU 2006 `test` (`default-w4 / RV64`, `26/29` in progress)**: **26/29** workloads
  completed so far (`100% rc=0`: `11/12` INT + `15/17` FP), **529.9B instructions** / 1.394T cycles
  over 7.75h, geomean IPC `0.2827` (INT `0.2962` / FP `0.2732`, aggregate IPC `0.3800`, +8.0% over
  KU5P `default`), e.g., `462.libquantum` `0.8628`, `456.hmmer` `0.7232`, `401.bzip2` `0.6956`,
  `447.dealII` `0.6341`, `464.h264ref` `0.5254` (**`1.75 / 1.46` / GHz**; final 3 workloads
  `481.wrf`, `482.sphinx3`, `483.xalancbmk` running on hardware).
- **KU5P SPEC CPU 2017 `test` (`default / RV64`)**: **23/23** workloads (`rc=0`), **1.40T
  instructions** / 4.87T cycles over 27.0h, geomean IPC `0.2533` (INT `0.2644` / FP `0.2451`,
  aggregate IPC `0.2874`), e.g., `525.x264_r` `0.6286`, `548.exchange2_r` `0.6304`, `541.leela_r`
  `0.6112`, `557.xz_r` `0.3778`.
- **KU15P SPEC CPU 2017 `test` (`default-w4 / RV64`)**: **23/23** workloads (`rc=0`), **1.38T
  instructions** / 4.45T cycles, geomean IPC `0.2761` (INT `0.2938` / FP `0.2633`, aggregate IPC
  `0.3105`, +9.0% over `default`), e.g., `525.x264_r` `0.7061`, `548.exchange2_r` `0.6625`,
  `541.leela_r` `0.6433`, `557.xz_r` `0.4248`.
- **KU15P SPEC CPU 2026 `test` (`default-w4 / RV64`)**: **25/26** workloads (`rc=0`, **2.74T
  instructions** / 5.61T cycles over 31.2h, geomean IPC `0.2749`, INT `0.2518` / FP `0.3023`,
  aggregate IPC `0.4875`), e.g., `772.marian_r` `0.9756` (1.76T insts), `750.sealcrypto_r`
  `0.9132`, `706.stockfish_r` `0.7277`, `777.zstd_r` `0.5928`, `731.astcenc_r` `0.4911`.
- **KU5P SPEC CPU 2026 `test` (`default / RV64`)**: **25/26** workloads (`rc=0`, **2.74T
  instructions** / 5.76T cycles over 32.0h, geomean IPC `0.2672`, INT `0.2422` / FP `0.2973`,
  aggregate IPC `0.4761`), e.g., `772.marian_r` `0.9902` (1.76T insts), `706.stockfish_r` `0.6501`,
  `750.sealcrypto_r` `0.6488`, `777.zstd_r` `0.5670`, `731.astcenc_r` `0.4493` (`0.06 / 0.10`
  across `13/14` INT + `8/12` FP scored workloads).
All runs demonstrate full real-hardware Linux + glibc + DDR4 stability while highlighting
DRAM-bound sensitivity (e.g., `507.cactuBSSN_r` IPC `~0.065`, `709.cactus_r` IPC `0.0609`)
without an L2 cache.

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
| RK-XCKU5P-F (`xcku5p`) | `default` / RV64 | `b2caaa2a` | 50 MHz | 181,583 (83.7%) | 170,444 / 53,421 | 84.5 / 0 / 41 | +0.084 ns |
| RK-XCKU5P-F (`xcku5p`) | `default` / RV64 | `b2caaa2a` | 75 MHz | 183,554 (84.6%) | 173,108 / 53,610 | 84.5 / 0 / 41 | +0.084 ns |
| RK-XCKU5P-F (`xcku5p`) | `middle-cache` / RV64 | `a14a6712` | 75 MHz | 194,040 (89.4%) | 178,995 / 48,345 | 92.5 / 8 / 41 | +0.003 ns |
| RK-XCKU5P-F (`xcku5p`) | `small-smp2` *(2-hart RVA23+Eth)* / RV64 | `a9069d08` | 50 MHz | 206,946 (95.4%) | 192,063 / 62,402 | 66 / 0 / 79 | +0.084 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default` / RV64 | `b2caaa2a` | 50 MHz | 189,066 (36.2%) | 169,539 / 53,409 | 98 / 6 / 41 | +0.012 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default` / RV64 | `590963bf` | 75 MHz | 195,320 (37.4%) | 173,654 / 53,743 | 98 / 6 / 41 | +0.006 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-w3` / RV64 | `4476652a` | 50 MHz | 221,628 (42.4%) | - | 99.5 / 6 / 41 | +0.016 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-smp2` *(2-hart, no-V)* / RV64 | `1d26af6e` | 50 MHz | 267,904 (51.3%) | 248,825 / 77,549 | 112.5 / 0 / 53 | +0.122 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-w4` / RV64 | `a14a6712` | 50 MHz | 301,726 (57.7%) | 279,961 / 71,213 | 104 / 6 / 41 | +0.016 ns |
| MLK-CU08-KU15P (`xcku15p`) | `default-w4-l2` / RV64 | `21c234a3` | 50 MHz | 311,272 (59.6%) | 290,070 / 80,992 | 134.5 / 12 / 41 | +0.012 ns |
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
