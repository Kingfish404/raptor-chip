# Raptor Benchmark Suites & Cross-Chip Reference Guide

This directory contains the bare-metal, simulator, and rich-OS Linux benchmark suites used to evaluate Raptor cores and SoCs. Because FPGA prototypes typically run at 50–100 MHz whereas commercial ASIC SoCs run at 1.5–4.5+ GHz, raw wall-clock scores alone conflate clock speed with microarchitectural efficiency. This document defines our frequency-normalized reporting methodology and provides curated, reproducible reference tables across commercial RISC-V, ARM, and x86_64 chips.

## 1. Benchmark Inventory

| Directory | Execution Environment | Primary Focus | Headline Metrics |
| --- | --- | --- | --- |
| [`coremark/`](coremark/) | Bare-metal / Linux | Embedded integer control & state machines | `CoreMark/MHz`, IPC |
| [`coremark-pro/`](coremark-pro/) | Bare-metal / Linux | Multi-workload integer & FP kernels (9 workloads) | Per-workload throughput & validation |
| [`embench/`](embench/) | Bare-metal / Linux | 19-workload embedded IoT suite | Geometric-mean speed vs baseline |
| [`unixbench/`](unixbench/README.md) | Rich-OS Linux | Pinned upstream `kdlucas/byte-unixbench` v6.0.1 (12-test OS & CPU suite) | `System Index`, **`Index / GHz`** |
| [`sysio/`](sysio/README.md) | Rich-OS Linux | STREAM memory, cache/DRAM chase latency, VFS/storage I/O, TCP/UDP networking, kernel IPC | `MiB/s/GHz`, `B/cyc`, `kIOPS/GHz`, `Mbps/GHz`, `cycles/op`, `Link %` |
| [`richos/`](richos/README.md) | Host / Linux Python | Unified aggregator for UnixBench, SysIO, `iperf3 -J`, and `fio --output-format=json` | Normalized Markdown / CSV / JSON scorecards |
| [`llm/`](llm/) | Bare-metal / Linux | `RLLMBench` fixed-point quantized LLM operator, inference & training kernels | `score_per_sec`, `score_per_mhz` |
| [`agent/`](agent/) | Bare-metal / Linux | `RAgentBench` irregular control-flow tool dispatch, RAG & FSM loops | `score_per_sec`, `score_per_mhz` |
| [`memprobe/`](memprobe/) | Linux | Cache hierarchy & pointer-chase latency probe | Cycles per load by working set |
| [`pagefault/`](pagefault/) | Linux | Virtual-memory page-fault microbenchmark | Cycles per fault |
| [`microbench/`](microbench/) / [`pipeline/`](pipeline/) | Bare-metal / Sim | Targeted ALU, branch, and pipeline hazard diagnostics | Cycles / IPC |

## 2. Frequency & Subsystem Normalization Methodology

To compare a 50 MHz FPGA implementation fairly against 1.5–4.3 GHz commercial silicon, every rich-OS suite reports both **raw** and **clock-normalized** metrics:

- **Compute & UnixBench**: Divide official scores by active core frequency in MHz (`CoreMark/MHz`, `DMIPS/MHz`) or GHz (`UnixBench Index / GHz`, `SPECrate / GHz`). Note that UnixBench's baseline (`10.0`) is a 60 MHz Sun SPARCstation 20-61 (`166.7 Index / GHz`).
- **Memory & Storage Bandwidth**: Normalize throughput to `MiB/s/GHz` and `bytes/cycle` (`MiB/s × 1.048576 / MHz`), and random I/O to `kIOPS/GHz` and `cycles/op`.
- **Network Stack**: Normalize bulk TCP throughput to `Mbps/GHz`, `cycles/byte`, and `Link %` (`Mbps / nominal_link_Mbps × 100%`), and transaction/packet rates to `ktrans/s/GHz`, `kpps/GHz`, and `cycles/op`.
- **Cache, Memory & Kernel Latency**: Convert wall-clock nanoseconds directly into core clock cycles (`cycles/op = ns × GHz`).
- **FPGA vs. ASIC Caveats**: Frequency normalization removes raw clock-rate bias, but two structural differences remain. First, a 50 MHz core attached to 333 MHz DDR4 observes far fewer core cycles to DRAM (`~65 cycles`) than a 2.4 GHz ASIC attached to LPDDR5 (`~357 cycles`), which favors latency-sensitive pointer chasing on FPGA. Conversely, a single 64-bit AXI FPGA memory port provides only `~1 B/cyc` peak STREAM bandwidth (versus `4–22 B/cyc` on wide multi-channel ASICs), and running an Ubuntu rootfs over NFSv3 imposes fixed network RPC latency on shell-spawning workloads (`Shell Scripts`).

## 3. Compute Reference (`CoreMark/MHz`, `DMIPS/MHz`, `SPECrate2017_int/GHz`)

Raptor rows are measured directly on real RTL (Verilator simulation or KU15P/KU5P FPGA hardware); peer rows compile authoritative vendor disclosures and public `riscv100.top` / EEMBC figures. For detailed Raptor preset breakdowns (including SPEC CPU 2006/2017/2026 and Geekbench 5), see [docs/performance.md](../../docs/performance.md).

| Processor / Core | ISA / Microarch | Issue Width | CoreMark / MHz | DMIPS / MHz | SPECrate2017_int / GHz | Source / Notes |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| ARM Cortex-M4 | ARMv7E-M In-Order | 1 | 3.42–3.54 | 1.25 | - | Published (EEMBC / ARM) |
| SiFive Rocket | RV64GC In-Order | 1 | 2.30–2.75 | 1.72 | ~0.25–0.35 | Published (SiFive / `riscv100.top`) |
| ARM Cortex-A55 | ARMv8.2 In-Order | 2 | 3.00–4.90 | 2.30–2.65 | 0.50–0.70 | Published (ARM / vendor reports) |
| SpacemiT X60 (K1) | RV64GCVB In-Order | 2 | 3.25–3.69 | 3.25 | ~0.55–0.65 | Published (SpacemiT) |
| SiFive U74 | RV64GC In-Order | 2 | 4.90–5.70 | 2.50 | 0.70–0.90 | Published (SiFive / `riscv100.top`) |
| **Raptor `default` (RV64)** | **RV64GCV OoO (16K L1, no L2)** | **2** | **5.76** *(BM)* / **4.96** *(Linux FPGA)* | **2.21–2.90** *(BM)* / **2.54–3.38** *(Linux)* | **0.71** *(RTL SimPoint)* / **0.61** *(KU5P FPGA)* | Real RTL (`default` preset) |
| **Raptor `default-w4` (RV64)** | **RV64GCV OoO (16K L1, no L2)** | **4** | **7.30** *(BM)* / **5.55** *(Linux FPGA)* | **2.97–3.91** *(BM)* / **3.57–4.85** *(Linux)* | **0.85** *(RTL SimPoint)* / **0.72** *(KU15P FPGA)* | Real RTL (`default-w4` preset) |
| **Raptor `default-w4-l2` (KU15P)** | **RV64GCV OoO (16K L1 + 512K L2)** | **4** | **6.14** *(Linux FPGA @ 50 MHz)* | - | - | Live KU15P Ubuntu 26.10 RAM `tmpfs` (`chrt -f 50`, IPC `1.986`) |
| ARM Cortex-A72 | ARMv8-A OoO | 3 | 4.70–6.00 | 4.70–5.40 | 1.00–1.20 | Published (ARM / `riscv100.top`) |
| XuanTie C910 / C920 | RV64GCV OoO | 3 | 6.96–7.20 | 5.80–6.00 | 1.20–1.60 | Published (T-Head / `riscv100.top`) |
| SiFive P550 | RV64GC OoO | 3 | 8.00+ | - | 1.20–1.40 | Published (SiFive) |
| ARM Cortex-A76 | ARMv8.2 OoO | 4 | 5.00–6.40 | 6.40 | ~1.50–1.80 | Published (ARM) |

## 4. Rich-OS Linux `byte-unixbench` v6.0.1 Reference (Single-Core)

Rows marked **Measured** were executed directly on real hardware using pinned upstream `kdlucas/byte-unixbench` v6.0.1 (`357c27188a54d3963bc4372dc7bf5c545e89e0fd`), compiled with `GCC -O3 -ffast-math`, pinned to a single idle big core (`./Run -c 1 -i 1`), with scratch on RAM `tmpfs`. Rows marked **Published** reflect community single-core baselines (e.g., `sbc.compare` and upstream UnixBench documentation).

| Platform / Processor | ISA / Microarch | Active Clock | Raw System Index | **Index / GHz** | Provenance & Notes |
| --- | --- | ---: | ---: | ---: | --- |
| Sun SPARCstation 20-61 | SPARCv8 | 0.060 GHz | 10.0 | **166.7** | Published (upstream UnixBench 10.0 reference anchor) |
| **Raptor `default-w4-l2` (KU15P FPGA)** | **RV64GCV (4W OoO, 16K L1 + 512K L2)** | **0.050 GHz** | **8.6** | **172.0** *(233.7 ex-Shell-NFS)* | **Measured** (Ubuntu 26.10 RVA23, Linux 7.3.5, NFSv3 rootfs) |
| T-Head TH1520 (LicheePi 4A) | RV64GCV (XuanTie C910, 3W OoO) | 1.850 GHz | ~340.0 | **~183.8** | Published (`sbc.compare` / community Linux baseline) |
| StarFive VisionFive 2 (JH7110) | RV64GC (SiFive U74, 2W In-Order) | 1.500 GHz | ~310.0 | **~206.7** | Published (`sbc.compare` single-core average) |
| **SpacemiT X100 (K3 big core)** | **RV64GCVH RVA23 (OoO ASIC)** | **2.400 GHz** | **627.7** | **261.5** *(292.4 ex-Shell)* | **Measured** (Linux 6.18.3, idle 2.4 GHz big core, local tmpfs) |
| Raspberry Pi 4 (BCM2711) | AArch64 (ARM Cortex-A72, 3W OoO) | 1.500 GHz | ~493.0 | **~328.7** | Published (`sbc.compare` single-core baseline) |
| **ARM Cortex-X925 (big core)** | **ARMv9.2 AArch64 (10W OoO ASIC)** | **3.900 GHz** | **2,449.7** | **628.1** *(600.3 ex-Shell)* | **Measured** (idle 3.9 GHz big core, local tmpfs) |
| Raspberry Pi 5 (BCM2712) | AArch64 (ARM Cortex-A76, 4W OoO) | 2.400 GHz | ~1,654.0 | **~689.2** | Published (`sbc.compare` single-core baseline) |
| **AMD EPYC 9255 (Zen 5)** | **x86_64 (8W OoO Server ASIC)** | **4.317 GHz** | **3,150.0** | **729.7** *(733.9 ex-Shell)* | **Measured** (Linux 7.0, single-core boost 4.317 GHz, local tmpfs) |

### 4.1 Direct-Measured 12-Sub-Test UnixBench Breakdown (`Index / GHz`)

All four columns below use the exact same `byte-unixbench` v6.0.1 sources and `-O3 -ffast-math` compiler flags:

| UnixBench Sub-Test | Raptor KU15P `w4-l2` (50 MHz) | SpacemiT X100 (2.40 GHz) | ARM Cortex-X925 (3.90 GHz) | AMD EPYC 9255 (4.32 GHz) | Notes |
| --- | ---: | ---: | ---: | ---: | --- |
| Dhrystone 2 (`dhry2reg`) | 476.0 | 732.0 | 1,671.3 | 1,647.9 | Integer loop & branch throughput |
| Double-Precision Whetstone | 164.0 | 289.3 | 569.3 | 471.3 | 1-pipe FPU on Raptor vs multi-pipe ASIC FPUs |
| Execl Throughput | **186.0** | 187.5 | 335.4 | 317.2 | Raptor matches SpacemiT X100 per GHz (`99.2%`) |
| File Copy 1024B (`fstime`) | 316.0 | 443.7 | 939.4 | 1,455.1 | VFS + page-cache copy on `/tmp` |
| File Copy 256B (`fstime`) | **422.0** | 362.7 | 733.2 | 928.1 | Raptor beats SpacemiT X100 (`+16.3%`) on syscall-heavy small copies |
| File Copy 4096B (`fstime`) | 324.0 | 755.7 | 1,532.4 | 2,735.2 | Bounded by 64-bit AXI DRAM bandwidth on FPGA |
| Pipe Throughput | **324.0** | 255.5 | 654.5 | 853.2 | Raptor beats SpacemiT X100 (`+26.8%`) |
| Pipe-based Context Switching | 72.0 | 133.7 | 397.9 | 275.5 | 16 KiB L1I/L1D misses during dual-process ping-pong |
| Process Creation (`spawn`) | 116.0 | 141.7 | 223.1 | 371.1 | `fork()` + `wait()` page-table copy (`82%` of X100) |
| Shell Scripts (1 concurrent) | 44.0 | 154.9 | 810.8 | 728.2 | Raptor executes Ubuntu `uutils` binaries over NFSv3 rootfs |
| Shell Scripts (8 concurrent) | 34.0 | 145.0 | 766.2 | 690.2 | Same NFSv3 rootfs exec bottleneck on Raptor |
| System Call Overhead | **286.0** | 195.3 | 310.3 | 570.7 | Raptor beats SpacemiT X100 (`+46.4%`) and reaches `92%` of Cortex-X925 |
| **10-Test Geomean (ex-Shell)** | **233.7** | **292.4** | **600.3** | **733.9** | Raptor reaches **`79.9%`** of SpacemiT X100 per GHz without NFS rootfs overhead |
| **Official 12-Test System Index / GHz** | **172.0** | **261.5** | **628.1** | **729.7** | Full official 12-test UnixBench score normalized per GHz |

## 5. Rich-OS Memory, Storage/VFS, Network & Kernel IPC Reference (`sysio`)

All four chips below were measured directly with [`app/benchmarks/sysio/sysio_bench.c`](sysio/sysio_bench.c) compiled with `GCC -O2 -std=gnu11` and pinned to a single idle core (`--suite all --io-label tmpfs --net-label loopback`). Bandwidth and rates are normalized per GHz (higher is better); cache, memory, syscall, IPC, and VM latencies are expressed directly in core clock cycles (`cycles/op`, lower is better).

| Subsystem | Metric (Unit) | Raptor KU15P `w4-l2` (50 MHz) | SpacemiT X100 (2.40 GHz) | ARM Cortex-X925 (3.90 GHz) | AMD EPYC 9255 (4.32 GHz) |
| --- | --- | ---: | ---: | ---: | ---: |
| **Memory** | STREAM Copy (`MiB/s/GHz`, higher ↑) | 884.3 *(0.93 B/cyc)* | 4,928.0 *(5.17 B/cyc)* | 23,744.2 *(24.9 B/cyc)* | 22,454.5 *(23.5 B/cyc)* |
| **Memory** | STREAM Triad (`MiB/s/GHz`, higher ↑) | 983.0 *(1.03 B/cyc)* | 3,892.1 *(4.08 B/cyc)* | 17,384.3 *(18.2 B/cyc)* | 21,100.9 *(22.1 B/cyc)* |
| **Memory** | L1D 16 KiB Chase Latency (`cycles`, lower ↓) | **4.18** *(83.6 ns)* | **4.01** *(1.67 ns)* | **4.02** *(1.03 ns)* | 5.00 *(1.16 ns)* |
| **Memory** | L2 192 KiB Chase Latency (`cycles`, lower ↓) | **13.38** *(267.6 ns)* | 23.53 *(9.81 ns)* | **5.01** *(1.28 ns)* | 14.98 *(3.47 ns)* |
| **Memory** | 16 MiB Working-Set Latency (`cycles`, lower ↓) | **65.52** *(1,310 ns, DDR4)* | 356.79 *(148.7 ns, DRAM)* | 20.32 *(5.21 ns, L3/SLC)* | 60.15 *(13.9 ns, L3)* |
| **Storage (`tmpfs`)** | Seq Write 64 KiB (`MiB/s/GHz`, higher ↑) | 226.7 | 634.5 | 1,712.2 | 1,526.1 |
| **Storage (`tmpfs`)** | Seq Read 64 KiB (`MiB/s/GHz`, higher ↑) | 387.0 | 900.7 | 6,140.6 | 5,976.9 |
| **Storage (`tmpfs`)** | Rand Read 4 KiB (`kIOPS/GHz`, higher ↑) | 117.2 *(8,535 cyc)* | 185.9 *(5,380 cyc)* | 447.7 *(2,234 cyc)* | 792.4 *(1,262 cyc)* |
| **Storage (`tmpfs`)** | Rand Write 4 KiB (`kIOPS/GHz`, higher ↑) | 86.3 *(11,591 cyc)* | 299.5 *(3,339 cyc)* | 305.0 *(3,279 cyc)* | 536.4 *(1,864 cyc)* |
| **Storage (`tmpfs`)** | VFS `create+stat+unlink` (`kops/s/GHz`, higher ↑) | 7.46 *(134k cyc)* | 13.31 *(75.1k cyc)* | 24.03 *(41.6k cyc)* | 30.03 *(33.3k cyc)* |
| **Network (`lo`)** | TCP TX Stream (`Mbps/GHz`, higher ↑) | 1,418.4 *(5.64 cyc/B)* | 4,025.1 *(1.99 cyc/B)* | 14,585.1 *(0.55 cyc/B)* | 12,708.8 *(0.63 cyc/B)* |
| **Network (`lo`)** | TCP RX Stream (`Mbps/GHz`, higher ↑) | 1,462.0 *(5.47 cyc/B)* | 5,426.0 *(1.47 cyc/B)* | 14,150.1 *(0.57 cyc/B)* | 12,907.9 *(0.62 cyc/B)* |
| **Network (`lo`)** | TCP 64B Request-Response (`ktrans/s/GHz`, higher ↑) | 6.10 *(164k cyc)* | 14.29 *(70.0k cyc)* | 37.66 *(26.6k cyc)* | 36.12 *(27.7k cyc)* |
| **Network (`lo`)** | UDP 1400B Packet Rate (`kpps/GHz`, higher ↑) | 20.23 *(49.4k cyc)* | 39.10 *(25.6k cyc)* | 73.37 *(13.6k cyc)* | 68.43 *(14.6k cyc)* |
| **Kernel / IPC** | `getpid()` Syscall (`cycles/op`, lower ↓) | **328.2** *(6.56 us)* | 563.8 *(235 ns)* | 401.6 *(103 ns)* | **214.5** *(49.7 ns)* |
| **Kernel / IPC** | Pipe Context Switch (`cycles/op`, lower ↓) | 17,806 *(356 us)* | 9,147 *(3.81 us)* | **3,213** *(824 ns)* | 4,548 *(1.05 us)* |
| **Kernel / IPC** | Pipe 64 KiB Bandwidth (`MiB/s/GHz`, higher ↑) | 177.7 | 679.3 | 1,067.5 | 1,056.5 |
| **Kernel / IPC** | `AF_UNIX` 64 KiB Bandwidth (`MiB/s/GHz`, higher ↑) | 201.8 | 668.5 | 2,696.2 | 2,830.5 |
| **Kernel / IPC** | 4 KiB Zero-Fill Page Fault (`cycles/op`, lower ↓) | 9,722 *(194 us)* | 5,737 *(2.39 us)* | 5,909 *(1.52 us)* | **2,380** *(551 ns)* |
| **Kernel / IPC** | `fork()+_exit()+wait()` (`cycles/op`, lower ↓) | 959k *(19.2 ms)* | 870k *(362 us)* | 483k *(124 us)* | **337k** *(78.0 us)* |
| **Composite** | **SysIO `norm_index / GHz`** (`mem / io / net / os`) | **57.5** (`102.7 / 69.1 / 45.4 / 33.9`) | **119.7** (`184.6 / 158.8 / 119.4 / 58.6`) | **316.0** (`757.1 / 382.8 / 312.2 / 110.2`) | **329.8** (`588.4 / 488.3 / 286.7 / 143.6`) |

Key takeaways from the cross-chip `sysio` comparison:

1. **Low-latency trap & cache pipeline**: Raptor `default-w4-l2` achieves **`4.18`-cycle** L1D load-to-use latency (matching SpacemiT X100 `4.01` and Cortex-X925 `4.02`), **`13.38`-cycle** 512 KiB L2 latency (1.76× fewer cycles than SpacemiT X100's `23.53`), and **`328.2`-cycle** `getpid()` syscall round-trip (faster per cycle than both SpacemiT X100 `563.8` and ARM Cortex-X925 `401.6`).
2. **Memory-bandwidth & cache-footprint scaling**: Commercial ASIC peers pair wider vector load/store paths (`128–512b`) and multi-channel LPDDR5/DDR5 (`4–22 B/cyc`) with multi-megabyte L2/L3 caches (`16 MiB` fits inside L3/SLC on Cortex-X925 and EPYC 9255). On Raptor KU15P, the single 64-bit AXI DDR4 interface caps STREAM Triad at `1.03 B/cyc`, directly explaining the gap in bulk `tmpfs` and `loopback` copy rates.

## 6. Real Hardware Physical Network & Storage (`KU15P @ 50 MHz`)

Beyond RAM `tmpfs` and loopback, `sysio.elf` evaluates real physical board peripherals (1GbE `eth0` via CM005 Ethernet bridge with non-coherent DMA, and root filesystem over `NFSv3` with `--fsync` durability enabled):

| Interface / Storage | Workload | Raw Measurement | Normalized (`/ GHz`) | Efficiency (`cyc/op` or `Link %`) |
| --- | --- | ---: | ---: | ---: |
| **Physical 1GbE (`eth0`)** | Board TCP RX Stream | **30.30 Mbps** | **606.0 Mbps/GHz** | `13.20 cyc/B` · `3.03%` of 1GbE |
| **Physical 1GbE (`eth0`)** | Board TCP TX Stream | **25.92 Mbps** | **518.4 Mbps/GHz** | `15.43 cyc/B` · `2.59%` of 1GbE |
| **Physical 1GbE (`eth0`)** | TCP 64B Request-Response | **773.4 trans/s** *(1.29 ms RTT)* | **15.47 ktrans/s/GHz** | `64.6k cyc/trans` |
| **Physical 1GbE (`eth0`)** | UDP 1400B Packet Rate | **8,933 pps** *(100 Mbps wire)* | **178.7 kpps/GHz** | `5,597 cyc/pkt` |
| **Network FS (`NFSv3 --fsync`)** | Seq Write 64 KiB (`fsync`) | **1.55 MiB/s** | 31.0 MiB/s/GHz | `30.8 cyc/B` |
| **Network FS (`NFSv3`)** | Seq Read 64 KiB | **22.75 MiB/s** | 455.0 MiB/s/GHz | `2.10 cyc/B` |
| **Network FS (`NFSv3`)** | Rand Read / Write 4 KiB | **5,507 / 2,421 IOPS** | 110.1 / 48.4 kIOPS/GHz | `9.1k / 20.7k cyc/IO` |
| **Network FS (`NFSv3`)** | VFS `create+stat+unlink` | **41.3 ops/s** *(24.2 ms/op)* | 0.83 kops/s/GHz | Network RPC-latency bound |

## 7. Reproducing & Comparing Against Your Own Hardware

```bash
# 1. Build static RV64 Linux bundles (UnixBench v6.0.1 + SysIO) and verify native unit tests
make -C app richos-build
make -C app richos-test

# 2. On the target RISC-V Linux board (stage binaries in /tmp RAM tmpfs, 50 MHz example):
raptor-unixbench --clock-mhz 50 --copies 1 --iterations 1 --result-dir /tmp/ub-out
sysio --suite all --clock-mhz 50 --io-dir /tmp --io-label tmpfs --net-label loopback > /tmp/sysio-local.log

# 3. Physical NIC measurement (run server on board or peer host, client on the other side):
#    Board: sysio --server --port 5209
#    Peer:  sysio --suite net --net-host <BOARD_IP> --port 5209 --clock-mhz 50 --link-mbps 1000 --net-label eth0 > /tmp/sysio-nic.log

# 4. Native comparison run on any x86_64 / AArch64 / RV64 Linux host:
make -C app/benchmarks/unixbench native-build
make -C app/benchmarks/sysio native-build
taskset -c <IDLE_CORE> app/build/native/sysio/sysio --suite all --clock-mhz <HOST_MHZ> > /tmp/peer-sysio.log
taskset -c <IDLE_CORE> app/build/native/unixbench/raptor-unixbench --clock-mhz <HOST_MHZ> --copies 1 --iterations 1

# 5. Generate unified normalized Markdown / CSV / JSON comparison scorecard:
python3 app/benchmarks/richos/report.py \
  --target "Raptor-KU15P-w4-l2-50MHz" --clock-mhz 50 --link-mbps 1000 \
  --unixbench /tmp/ub-out/unixbench.log \
  --sysio /tmp/sysio-local.log \
  --sysio /tmp/sysio-nic.log \
  --markdown /tmp/richos-report.md --csv /tmp/richos-report.csv --json /tmp/richos-report.json
```
