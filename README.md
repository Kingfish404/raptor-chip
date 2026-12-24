# Raptor Project

[![Benchmark](https://github.com/Kingfish404/raptor-chip/actions/workflows/benchmark.yaml/badge.svg)](https://github.com/Kingfish404/raptor-chip/actions/workflows/benchmark.yaml) [![App](https://github.com/Kingfish404/raptor-chip/actions/workflows/app.yaml/badge.svg)](https://github.com/Kingfish404/raptor-chip/actions/workflows/app.yaml) [![STA](https://github.com/Kingfish404/raptor-chip/actions/workflows/sta.yaml/badge.svg)](https://github.com/Kingfish404/raptor-chip/actions/workflows/sta.yaml)

[![ISA](https://img.shields.io/badge/ISA-RV32%2FRV64%20%2B%20V%201.0-192f60?style=flat&logo=riscv&logoColor=white)](./docs/README.md#isa-scope) [![RVA23S64](https://img.shields.io/badge/RV64-RVA23S64-660874?style=flat)](./docs/README.md#rva23s64-support) [![marchID](https://img.shields.io/badge/marchID-0x32-660874?longCache=true&style=flat&colorA=192f60&colorB=660874)](https://github.com/riscv/riscv-isa-manual) [![Privilege](https://img.shields.io/badge/Priv-M%2FS%2FU%20%2B%20Sv32%2FSv39%2FSv48%20%2B%20PMP-660874?longCache=true&style=flat&colorA=192f60&colorB=660874)](./docs/uarch.md) [![FPGA](https://img.shields.io/badge/FPGA-LiteX-192f60?longCache=true&style=flat&colorA=192f60&colorB=660874)](./fpga/) [![License](https://img.shields.io/github/license/Kingfish404/raptor-chip?label=License&longCache=true&style=flat&logo=apache&logoColor=white&colorA=192f60&colorB=660874)](./LICENSE)

> It is possible to invent a single machine which can be used to compute any computable sequence. -- Alan Turing, 1936

Raptor is a configurable **RV32/RV64 superscalar, out-of-order RISC-V core** with
register renaming, precise in-order retirement, TAGE prediction, scalar floating
point and an integrated vector unit. The SystemVerilog RTL uses a Chisel decoder
generator. The repository includes Verilator/NEMU simulation, OpenSBI/Linux
boot, FPGA integration and open-PDK synthesis and timing flows.

## ISA and profiles

| XLEN with the `default` preset | ISA | Application profiles | Virtual memory |
| --- | --- | --- | --- |
| RV32 | RV32IMAFDC + V 1.0 | RVI20U32 | Sv32 / Bare |
| RV64 (`-DRAPT_RV64`) | RV64IMAFDC + V 1.0 + H | [RVA23U64] user mode, [RVA23S64] supervisor mode | Sv39 / Sv48 / Bare, with Sv39x4 / Sv48x4 guest-physical translation |

[RVA23U64]: ./docs/README.md#rva23u64-support
[RVA23S64]: ./docs/README.md#rva23s64-support

The RV64 user profile adds Zvbb, Zvfhmin, Zvkt, Zfa, Zawrs and Ssnpm for Supm.
The RV64 supervisor profile adds Sha/H guest execution, Svnapot mappings,
supervisor and virtual-supervisor timers (Sstc), and counter overflow and
privilege filtering (Sscofpmf). Both XLENs support Svade and Svinval.

`default`, `default-*`, `large` and RV64 `chip64-rva23` enable V 1.0 with
**VLEN=128 and ELEN=64**. The other presets leave V off by default.
`RAPT_NO_RVA23S64` selects the RV64 user profile with the baseline supervisor
configuration. `RAPT_NO_RVA23U64` selects baseline V, and `RAPT_NO_VPU`
selects scalar execution. See the [ISA scope](./docs/README.md#isa-scope).

```
Core:       raptor (M/S/U, with HS/VS/VU in the RV64 hypervisor configuration)
PMP:        8 usable entries, TOR / NAPOT, 4 KiB granularity, L-bit lockable
Interrupts: CLINT (mtime, mtimecmp, msip) + PLIC (31 sources, M/S contexts) + DW WDT

Core boundary: l2_client_if via rapt_coherence_hub (snoop coherence for NHARTS >= 2;
               zero-overhead bypass when NHARTS = 1) to cluster-level rapt_l2_subsystem.
Bus Interface: AXI4, XLEN-bit data/addr containers, 4-bit ID; up to 8 burst-capable reads.
               Writes use independent AW/W handshakes: single-beat stores and dirty-line words,
               multi-beat Zicboz CBO.ZERO. Without L2, RAPT_POSTED_WRITES bounds cacheable writes
               in flight (default 4). Write-through stores may complete at bus capture; buffered
               writebacks retain their data and complete only on the corresponding B response.
Addresses: 32-bit physical by default in both modes; RV64 RAPT_PADDR_BITS=32..38.
           RV64 stores PCs in 64 bits with H enabled (49 bits sign-extended when H is off).
Default uarch: decode / rename / dispatch / commit = 2 (direct prefix dispatch);
               2 integer ALU ports, ROB=32, ALQ=8, BRQ=8, MDQ=4, FPQ=8, IOQ=8, SQ=8,
               32-entry Store-Set Lite MDP, 6 completion ports, 12 branch checkpoints,
               integer PRF=64, physical FPRF=64 x 64-bit.
Prediction: TAGE (5/18/64 hist) + 512-entry 4-way BTB + 32-entry ITT + 32-entry loop + 8-entry RAS.
Caches: L1I/L1D = 16 KiB each, 4-way, 64 B lines; L1I hit-under-prefetch + 8-entry FDIP;
        L1D write-back, 4 MSHRs (6 in default-w4 / default-w4-l2), 2 writeback buffers,
        16-entry best-offset load prefetcher.
        ITLB=16; DTLB=64 (2-way, load/store replicas); shared L2 TLB=512 (4-way).
        No L2 cache in default; default-l2 / default-w4-l2 / chip64-rva23 enable 512 KiB
        (default-w4-l2-smp2: 256 KiB), 8 ways.

Verification: RISCOF / ACT4, scalar, vector and guest-mode difftest, RVFI and SVA.
```

Scalar F/D/Zfhmin operations use an out-of-order FPQ (4-stage FMA) and 64 physical 64-bit
registers. Retirement updates the committed FP map. A branch checkpoint restores
the speculative FP map and reclaims younger destinations on fast rewind. Vector instructions
issue through the integer system path into a 1R1W banked VRF with ROB-head authorization
(`default-w4*`, `large`, and `chip64-rva23` enable a 4-entry decoupled VIQ and VLSU/VALU chaining).
The VPU shares translation, protection and L1D with the scalar pipeline and
reports precise traps with `vstart` for restart. See the [VPU manual](./docs/vpu.md).

## Performance

Selected benchmark results for the configurations below. FPGA run Linux with a 50 MHz core and 333 MHz DDR4 UI. BM means bare-metal.

| SW & HW Environment | Preset Config / XLEN | DMIPS/MHz | CM/MHz | Embench-IoT | SPECrate 2006/2017/2026 ((INT/FP)/GHz) |
| --- | --- | ---: | ---: | ---: | ---: |
| BM sim | default/RV32 | 2.04-2.62 | 5.9603 | 2.1841x | - |
| BM sim | default/RV64 | 2.21-2.90 | 5.7562 | 2.2329x | - |
| BM sim | default-w4/RV64 | 2.97-3.91 | 7.3031 | 3.1095x | - |
| Linux sim | default/RV32 | 2.03-2.66 | 4.9597 | 1.9114x | - |
| Linux sim | default/RV64 | 2.54-3.38 | 3.7205 | 2.1333x | 5.60/4.68, 0.71/0.63, 0.29/0.34 |
| Linux sim | default-w4/RV64 | 3.57-4.85 | 4.5578 | 2.8790x | 6.47/5.48, 0.85/0.76, 0.38/0.40 |
| FPGA, KU5P | default/RV64 | 2.46-3.38 | 4.3451 | 1.4811x | 3.70/2.76, 0.61/0.35, 0.19/0.20 |
| FPGA, KU15P | default-w4/RV64 | 3.37-4.96 | 5.5510 | 1.9654x | 4.16/3.10, 0.72/0.40, 0.22/0.23 |

All figures are measured directly on RTL (Verilator or FPGA; no architectural models).
DMIPS/MHz reports strict (`-O3 -fno-inline`) to standard (`-O3 -fno-inline-functions`) with
`-mno-strict-align`; Embench-IoT is the 19-workload geomean vs KU5P (50 MHz scaling); KU5P
(`default`) scores 3 / 3 and KU15P (`default-w4-l2`) scores 4 / 4 (SC/MC, 1 hart @ 50 MHz) in
Geekbench 5.4.1 Preview (`+67.7%` / `+55.7%` SC geomean throughput over prior RTL).
SPEC CPU 2006/2017/2026 scores (`-O2 -march=rv64gc`; not official SPEC submissions) use RTL
Linux SimPoint in simulation and full `test`-set IPC (`78/78` per board) on no-L2 DDR4 FPGA --
see [Performance Evaluation](./docs/performance.md) for details.

### PPA

Open-PDK pre-layout synthesis and STA on the `rapt` cluster (`Yosys + Slang + OpenSTA`,
`MEMORY=sram`; each PDK column reports `Fmax [MHz] / Area [mm^2] / Power [mW]`):

| Preset/XLEN | Rev | ASAP7 (7nm) | NanGate45 (45nm) | SKY130HD (130nm) |
| --- | --- | ---: | ---: | ---: |
| small/RV32 | 208295c | 230.6 / 0.100 / 4.36 | 213.6 / 0.927 / 42.7 | 32.7 / 4.630 / 71.6 |
| small/RV64 | 208295c | 210.5 / 0.117 / 2.41 | 176.7 / 1.099 / 36.9 | 32.7 / 5.594 / 79.5 |
| default/RV32 (no-V) | 8272b1d | 213.0 / 0.085 / 14.3 | 159.3 / 0.789 / 63.4 | 36.2 / 4.362 / 38.7 |
| default/RV64 (no-V) | 8272b1d | 176.9 / 0.114 / 24.7 | 127.8 / 1.096 / 102.0 | 30.3 / 6.104 / 137.0 |
| default/RV32 | b671438 | - | 120.3 / 4.815 / 518.0 | - |

Fmax includes external I/O delays (`50 MHz` target on RV32 ASAP7/NanGate45, `25 MHz` on RV64
and SKY130HD); register-to-register Fmax reaches `307.4 / 273.3 MHz` on `small` ASAP7
(RV32/RV64) and `150.8 MHz` on `default/RV32` NanGate45. Routed Vivado FPGA SoCs close timing
from `36.1k` LUT (`chip32-small/RV32`, Arty A7 @ 20 MHz) and `109.8k` / `208.0k` LUT (`small` /
`default` RV64, KU5P @ 75 MHz) to `305.0k` / `330.0k` LUT (`default-w4` / `default-w4-l2` RV64,
KU15P @ 50 MHz) and coherent multi-hart `small-smp2` (`139.6k` / `206.9k`, KU5P), `default-smp2`
(`343.7k`, KU15P) and 4-hart `middle-smp4` (`380.7k`, KU15P) -- see
[PPA Details](./docs/performance.md#6-ppa-open-pdk-sta-and-fpga-implementation).

## Microarchitecture

Sizes are for the `default` preset. See [Microarchitecture](./docs/uarch.md) for detailed
pipeline stages and block contracts. Boundary arrows name the connected blocks and signals.

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 18, "rankSpacing": 30, "padding": 10}}}%%
flowchart TB
  subgraph CORE["rapt_core"]
    direction TB
    subgraph PIPE["Instruction pipeline"]
      direction TB
      subgraph FE["rapt_frontend | decode 2"]
        direction LR
        subgraph BPU["BPU"]
          direction TB
          TAGE["TAGE DIRP<br/>1024 bimodal + 3 x 1024 tagged<br/>history 5 / 18 / 64<br/>2nd branch side query"]
          BTB["BTB 512 | 4-way<br/>ITT 32 | Loop 32"]
          RAS["RAS 8"]
          HIST["GHR / PHR"]
          TAGE ~~~ BTB & RAS & HIST
        end
        IFU["IFU<br/>6-halfword lookahead<br/>held suffix"]
        FQU["FQU 4<br/>stream queue"]
        IDU["IDU 2<br/>early resteer"]
        BPU <-->|predict / update| IFU
        IFU --> FQU --> IDU
        IDU -. resteer .-> IFU
      end
      subgraph BE["rapt_backend | rename / dispatch / commit 2 / 2 / 2"]
        direction TB
        subgraph ORD["Rename and dispatch"]
          direction LR
          RNU["RNU | RNQ 8 | rename_pipe 4<br/>MAP / RAT / free bitmap<br/>12 branch checkpoints"]
          OPS["Operand stage 2"]
          ROU["ROU | UOQ 8 | ROB 32<br/>direct prefix dispatch"]
          DPU{{"DPU 2<br/>capacity-aware router"}}
          RNU --> OPS --> ROU --> DPU
        end
        ALQ["ALQ 8<br/>ALU0 + CSR / system<br/>ALU1"]
        BRQ["BRQ 8<br/>branch unit"]
        MDQ["MDQ 4<br/>pipelined MUL<br/>radix-8 DIV"]
        FPQ["FPQ 8 | FEU<br/>F / D / Zfhmin"]
        VPU["VPU | V 1.0<br/>VLEN 128 | ELEN 64<br/>1R1W VRF | ROB-head auth"]
        LSU["LSU | IOQ 8 | dual-AGU<br/>MDP 32 | unified SQ 8"]
        CPL["Completion x6 | N+4<br/>completion register"]
        PRF["Integer PRF 64<br/>4R / 6W"]
        FPR["Physical FPRF 64 x 64<br/>32 architectural FPRs"]
        CMU["CMU<br/>in-order commit 2"]
        CSR["CSR | M / S / U<br/>traps | Sv32 / Sv39 / Sv48 | PMP"]
        ORD --> ALQ & BRQ & MDQ & FPQ & LSU
        ALQ -->|vector issue| VPU
        ALQ & BRQ & MDQ & FPQ & LSU --> CPL
        VPU -->|system completion port| CPL
        CPL -->|wakeup + writeback| ORD
        CPL -->|writeback| PRF & FPR
        ORD <-->|operand read| PRF & FPR
        ORD <-->|"ROU -> ROB head<br/>CMU -> RNU retire / free mappings"| CMU
        ORD -. ROU: store commit .-> LSU
        CPL ~~~ CMU
        ALQ --- CSR
      end
      FE <-->|"IDU -> RNU<br/>BRQ recovery<br/>CMU flush / redirect / BPU training"| BE
    end
    subgraph MEM["rapt_memory"]
      direction TB
      subgraph SHMEM["Shared TLB & PMP"]
        direction LR
        L2TLB["Shared L2 TLB 512 | 4-way"]
        PMPC["PMP x8 | TOR / NAPOT | 4 KiB<br/>fetch / load-store / PTW checks"]
      end
      subgraph IMEM["I-side"]
        direction TB
        ITLB["ITLB 16 | fully associative"]
        L1I["L1I 16 KiB | 4-way | 64 B<br/>hit-under-PF | 8-entry FDIP<br/>sequential pre-read"]
        IPTW["IPTW | Sv32 / Sv39 / Sv48"]
        ITLB --- L1I
      end
      subgraph DMEM["D-side"]
        direction TB
        DTLB["DTLB 64 | 2-way<br/>load / store replicas"]
        L1D["L1D 16 KiB | 4-way | 64 B<br/>VIPT | write-back | deg-2 PF<br/>4 MSHRs | 2 writeback buffers"]
        DPTW["DPTW | Sv32 / Sv39 / Sv48 | Svade"]
        DTLB --- L1D
      end
      BUS["rapt_bus | request IDs | D / PTW > MSHR > L1I"]
      L2TLB <-. I miss .-> ITLB
      L2TLB -. I walk .-> IPTW
      L2TLB <-. D miss .-> DTLB
      L2TLB -. D walk .-> DPTW
      PMPC -. check .-> L1I & IPTW & DPTW & L1D
      L1I & IPTW & DPTW & L1D --> BUS
    end
    PIPE <-->|"IFU <-> L1I<br/>LSU & VPU <-> L1D<br/>CSR -> PMP / satp"| MEM
  end
  subgraph CLU["rapt | cluster interconnect"]
    direction LR
    subgraph L2S["rapt_l2_subsystem | always present"]
      direction LR
      AXIM["AXI4 master<br/>up to 8 reads"]
      L2["L2 | default: management only<br/>default-l2 / default-w4-l2: 512 KiB"]
      RBUF["AXI R buffer<br/>with L2 enabled"]
      AXIM --> L2 --> RBUF
    end
    ARB["Debug arbiter"]
    RTR["AXI router<br/>1 master / 3 targets"]
    CLINT["CLINT<br/>mtime / mtimecmp / msip"]
    PLIC["PLIC 31<br/>M / S contexts"]
    DBG["JTAG DTM<br/>Debug Module"]
    EXT["Off-chip AXI<br/>memory / LiteX SoC"]
    L2S --> ARB --> RTR
    DBG -->|SBA| ARB
    RTR --> CLINT & PLIC & EXT
  end
  CORE <-->|"rapt_bus <-> l2_client_if<br/>CLINT / PLIC -> CSR interrupts<br/>DM <-> halt / GPR access"| CLU
```

## Setup & Quick Start

```shell
# Install the common development toolchain (FPGA/PDK setup is separate)
make setup
# or if just want to setup RTL workspace
make setup-rtl

# Show all available targets
make help
# or pack all SV files into one
make verilog pack

# Setup for IDE/LSP support
make compile-commands
```

### 1. NEMU (Software Emulator)

```shell
# Configure, build and run NEMU (riscv32)
make run-nemu32

# Or step by step
make build-nemu32           # configure and build
make run-nemu32             # run

# Interactive menuconfig
make menuconfig-nemu32
```

### 2. Simulation (Verilator)

```shell
# Full pipeline: generate RTL -> configure -> build -> run
make run-rv32

# Or step by step
make verilog              # Chisel -> SystemVerilog
make configure-rv32      # apply simulator configuration only
make build-rv32          # build Verilator simulator
make run-rv32            # run simulation

# Run with args
make run-rv32 ARGS="-b -n"    # -b: batch mode [default], -n: no wave trace
make run-rv32 IMG=path/to.bin  # load custom image
# Add reproducible 0..8-cycle delays to each AXI memory beat/response
make run-rv32 ARGS="-b -n --mem-random-delay=8 --mem-random-seed=1"
# Interactive menuconfig
make menuconfig-rv32
```

#### RV64 Mode

The processor supports RV64 via a compile-time switch (`-DRAPT_RV64`). RV32 and RV64 use separate configuration and model caches; no manual `make clean` is needed. See [simulator builds](sim/README.md).

```shell
# Build and run in RV64 mode (convenience targets)
make build-rv64
make run-rv64 ARGS="-b -n"
# Or explicitly pass VFLAGS
make run-rv32 VFLAGS="-DRAPT_RV64" ARGS="-b -n"
```

### 3. Benchmarks

```shell
# Run riscv32
make coremark-rv32 ARGS="-b -n"
make microbench-rv32 ARGS="-b -n"
# Run riscv64
make coremark-rv64 ARGS="-b -n"
make microbench-rv64 ARGS="-b -n"
# Run sim with reproducible random AXI memory delays (also supports -rv64)
make coremark-rv32 SIM_RANDOM_DELAY=31 SIM_RANDOM_SEED=1
make microbench-rv32 SIM_RANDOM_DELAY=31 SIM_RANDOM_SEED=42
# Run on ysyxSoC
make coremark-ysyxsoc ARGS="-b -n"
make microbench-ysyxsoc ARGS="-b -n"
# Run on NEMU in both XLEN modes
make coremark-nemu32 ARGS="-b -n"
make microbench-nemu32 ARGS="-b -n"
make coremark-nemu64 ARGS="-b -n"
make microbench-nemu64 ARGS="-b -n"
```

### 4. Applications running on riscv-pk

```shell
# Build and run hello world on NPC
make app-hello-rv32
# Build and run CoreMark on NPC
make app-coremark-rv32 ARGS="-b -n"
# Use the RV64 pk and simulator
make app-hello-rv64
make app-coremark-rv64 ARGS="-b -n"
# Build and run Embench-IoT on NPC
make app-embench-rv32 ARGS="-b -n"
# Build riscv-pk (separate from the OpenSBI/Linux flow)
make app-pk-build
```

### 5. Linux Kernel Boot

```shell
# Boot Linux on NEMU (requires OpenSBI payload built first)
make linux-boot-nemu32
# Boot RV32GC Buildroot Linux on NEMU (downloads/re-wraps the image as needed)
make linux-boot-nemu32gc
# RV64GC equivalent
make linux-boot-nemu64gc
# Boot Linux on NPC (NEMU difftest is enabled by default)
make linux-boot-rv32
make linux-boot-rv64gc
# See detailed instructions
# docs/linux_kernel.md, linux/README.md
```

### 6. Verification

```shell
# Random instruction fuzzing with difftest (NPC vs NEMU)
make verify-fuzz
make verify-fuzz-inf      # continuous until Ctrl-C / failure
# Signature-based ISA corner-case tests
make verify-sigtest
# RISCOF classic compliance tests (without difftest)
make verify-riscof-classic
make verify-riscof-classic-nemu
# Official RISCOF compliance (riscv-arch-test, sail reference)
make verify-riscof
# Verilator line/toggle coverage
make verify-coverage
# Run the lightweight fuzz + signature suites
make verify-light
# Inspect and run the parallel CoreMark, STA and FPGA regression
make regression-plan
make regression
# See verification/README.md for SVA, formal (RVFI), and ACT4 details
```

For integrated RVV and RVA23 checks, see the
[vector test commands](./docs/vpu.md#core-configuration-and-architectural-state)
and the [RV64 supervisor checks](./docs/getting-started.md#verify-the-rv64-supervisor-profile).

### 7. FPGA

See [MLK-CU08-KU15P](fpga/mlk-cu08-ku15p/README.md) for the SystemVerilog SoC,
UART boot ROM, BRAM/DDR4 configurations and Vivado build commands. For example:
`make -C fpga/mlk-cu08-ku15p sim XLEN=64 MEMORY=bram`.

For **MLK-CU08 RV32/RV64 Linux with Ethernet and BIOS `netboot`**, follow the [paired build/load quick start](fpga/litex/README.md#cu08-rv32rv64-netboot-build-and-load) and then [TFTP bundle preparation](fpga/litex/NETBOOT.md). Ethernet is **disabled by default** (`WITH_ETHERNET=0`), including Linux CPU variants. A plain build therefore does not provide BIOS `netboot`. Build and load must use the same Ethernet settings and output directory; `fpga-load` loads an existing bitstream and does not rebuild it.

For the CU08 netboot profile, run from `fpga/litex`: `make fpga-netboot-rv32-build`,
then `make fpga-netboot-rv32-load`. Replace `rv32` with `rv64` for RV64. These paired
targets use the same Ethernet/CPU settings and isolated output directories; see
the linked guide for prerequisites, payload paths and TFTP setup.

Boot an unmodified Ubuntu **26.10** or **26.04 LTS** cloud image with
[mainline EBBR](./docs/ebbr.md) on QEMU or a configured single-hart KU15P / KU5P.
Start with `make -C linux ubuntu-ebbr-fetch`. The KU5P and KU15P also support
[board kernels with TFTP and NFS](./fpga/common/DISTRO.md).

```shell
# --- LiteX SoC ---
cd fpga/litex
make setup                          # one-time: install LiteX + register Raptor CPU
make pack                           # pack RTL into single .sv
make sim                            # Verilator sim with LiteX BIOS
make coremark                       # build + run CoreMark in sim
make embench                        # build + run all Embench-IoT benches
make linux32                        # build + run Linux payload in sim (make linux64 for RV64)

# Tang Mega 138K Pro hardware flow
make fpga-build BOARD=tang_mega_138k_pro # synth + P&R bitstream
make fpga-load BOARD=tang_mega_138k_pro  # load to SRAM (volatile)
make fpga-flash BOARD=tang_mega_138k_pro # write to external SPI flash
make fpga-console                   # open UART console

# MLK-CU08-KU15P Linux over Ethernet
make fpga-netboot-rv64-check RAPT_CONFIG=default
make fpga-netboot-rv64-build RAPT_CONFIG=default
# Follow the netboot guide to serve, load and boot the image.
```

## Build and Run (Manual)

> The following commands are equivalent to the `make` targets above,
> useful if you need finer-grained control.

```shell

# 0. environment variables for direct subdirectory workflows
source ./env.sh

# 1. build and run NEMU
cd $NEMU_HOME && make riscv32_defconfig && make && make run
cd $NEMU_HOME && make riscv32_linux_defconfig && make && make run

# 2. build and run NPC
cd $RAPTOR_HOME/tools/decodegen && make verilog
cd $NSIM_HOME && make o2_difftest_defconfig && make && make run
cd $NSIM_HOME && make o2linux_difftest_defconfig && make && make run
cd $NSIM_HOME && make menuconfig && make ARCH=riscv32-npc run

# 3. build and run the program you want

## n. running nanos-lite on nemu
cd $NAVY_HOME && make ISA=$ISA fsimg
cd $NAVY_HOME/apps/menu && make ISA=$ISA install
cd $RAPTOR_HOME/abstract-machine/app/nanos-lite && make ARCH=$ISA-nemu update run
cd $RAPTOR_HOME/abstract-machine/app/nanos-lite && make ARCH=$ISA-nemu run
## n.vme running nanos-lite on nemu with VME
cd $RAPTOR_HOME/abstract-machine/app/nanos-lite && make ARCH=$ISA-nemu update run ARGS="-b" VME=1

## n+1. running busybox on nemu (Linux required)
cd $NAVY_HOME/apps/busybox && colima ssh # login to Linux container
make ARCH=riscv32-nemu install

## 2n. running microbench/coremark on npc
cd $RAPTOR_HOME/abstract-machine/app/am-kernels/benchmarks/coremark_eembc && \
    make ARCH=riscv32-npc run ARGS="-b -n"
cd $RAPTOR_HOME/abstract-machine/app/am-kernels/benchmarks/microbench && \
    make ARCH=riscv32-npc run ARGS="-b -n"
# ARGS="-b -n" is optional, -b is for batch mode [default], -n is for no wave trace

## package all sv files into one
cd "$NSIM_HOME" && make pack
```

## Run Linux Kernel

See [Linux Kernel](./docs/linux_kernel.md)

## Reference & Acknowledgements

- [Specifications - RISC-V International](https://riscv.org/technical/specifications/)
- [riscv/riscv-isa-manual: RISC-V Instruction Set Manual](https://github.com/riscv/riscv-isa-manual)
- [riscv-software-src/riscv-unified-db: Machine-readable database of the RISC-V specification, and tools to generate various views](https://github.com/riscv-software-src/riscv-unified-db)
- ["一生一芯"](https://ysyx.oscc.cc/)
- [The Evolving RISC-V Architectures](https://riscv100.top/)
