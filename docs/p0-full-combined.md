# P0 combined integration and measurements

The combined RTL at `db1bb982` on `opt/p0-full-combined` integrates
`e24df5cc` (peripherals), `7ed02266` (memory) and `ef632a6e` (RVV).
Paired entries in the benchmark and block timing tables show
`d489d3b4` first and the final combined RTL second.

## Full-core Verilator and NEMU

RV64 `default-w4-l2` ran four interleaved framebuffer streams 1.398x
faster with 32 cycles of added read latency. SET, COPY and ZERO eliminated
all 192 destination reads. On the same preset, e8 gather sped up 22.105x
and the FP32 sum sped up 5.515x. CoreMark IPC rose 0.50% on W4-L2, rose
0.03% on RV64 `default` and held steady on RV32.

Each cycle entry gives **base / combined (speedup)**. Speedup uses
base cycles divided by combined cycles. IPC uses combined divided by base.
Framebuffer rows name the injected read latency in cycles.

| Workload | RV64 default-w4-l2 | RV64 default | RV32 default |
|---|---:|---:|---:|
| Linear, 0 | 22021 / 17907 (1.230x) | 15044 / 13366 (1.126x) | 29512 / 29512 (1.000x) |
| Linear, 32 | 28078 / 24658 (1.139x) | 22250 / 21001 (1.059x) | 34915 / 34915 (1.000x) |
| Linear, 64 | 36388 / 33309 (1.092x) | 29800 / 27978 (1.065x) | 43354 / 43354 (1.000x) |
| Four streams, 0 | 23939 / 18132 (1.320x) | 15398 / 13330 (1.155x) | 28666 / 28666 (1.000x) |
| Four streams, 32 | 32013 / 22900 (1.398x) | 23927 / 21559 (1.110x) | 38413 / 38413 (1.000x) |
| Four streams, 64 | 39460 / 28269 (1.396x) | 33770 / 30673 (1.101x) | 47574 / 47574 (1.000x) |
| SET, 4 KiB | 6404 / 3365 (1.903x) | 1860 / 1602 (1.161x) | 3318 / 3318 (1.000x) |
| COPY, 4 KiB | 8712 / 4915 (1.773x) | 3386 / 2987 (1.134x) | 5791 / 5791 (1.000x) |
| ZERO, 4 KiB | 5552 / 2541 (2.185x) | 1027 / 771 (1.332x) | 1449 / 1449 (1.000x) |
| Pixman, 16 iterations | 3897 / 3378 (1.154x) | 35364 / 3384 (10.450x) | 35389 / 7937 (4.459x) |
| Pixman, 14 warm iterations | 3318 / 2884 (1.150x) | 30926 / 2898 (10.671x) | 30926 / 6902 (4.481x) |
| AXPY e32 m4, 31 added iterations | 4179 / 2908 (1.437x) | 4230 / 2823 (1.498x) | 8495 / 7961 (1.067x) |
| vfredusum e32 m4, 32 ops | 7153 / 1297 (5.515x) | 7153 / 7153 (1.000x) | 7153 / 7153 (1.000x) |
| vrgather e8 m4, 32 ops | 16557 / 749 (22.105x) | 16689 / 749 (22.282x) | 16691 / 749 (22.284x) |
| vrgather e32 m4, 32 ops | 4269 / 749 (5.700x) | 4401 / 749 (5.876x) | 4401 / 749 (5.876x) |
| memcpy, 512 B | 248 / 228 (1.088x) | 501 / 233 (2.150x) | 1265 / 1265 (1.000x) |
| CoreMark, 2 iterations | 319649 / 318063 (1.005x) | 400620 / 400491 (1.000x) | 390228 / 390228 (1.000x) |
| CoreMark IPC | 2.02182 / 2.03191 (1.005x) | 1.61318 / 1.61370 (1.000x) | 1.59001 / 1.59001 (1.000x) |

- The framebuffer test reads and checksums 64 KiB. The table uses the
  guest's `mcycle` interval for a linear scan and four interleaved streams.
- Stream rows include startup and the final `fence.i` at +12 read latency.
  Separate `VERIFY` images clean, flush, invalidate and check every word.
- Pixman uses the retirement window in `rvv_pixman.S` at 16 pixels per
  iteration. The warm interval excludes the first and last iterations.
  AXPY subtracts the one-iteration run from the 32-iteration run.
  Reduction, gather and copy use the guest counters in `vector_pair.S`.
- CoreMark uses two iterations at +12, with 646,274 (RV64) or 620,466 (RV32) committed instructions
  and final CRC `0x72be`. These short runs report IPC only. They trigger
  CoreMark's minimum-duration warning and cannot yield an official score.
- The image inputs match within each pair. NEMU compared all 32 vector
  registers and seven vector CSRs. Pixman retirement signatures matched
  at `55d6bdf1fe21dda5` on RV64 and `d5cea111fe21dda5` on RV32. The
  only baseline change was a passive inner AW/W trace in the simulation
  harness under `RAPT_AXI_OBSERVE`.

### Write traffic

For the W4-L2 RV64 tests, each 4 KiB destination has 64 cold lines.
Read-for-ownership (RFO) counts below include only accepted outer reads
in the destination range. COPY source reads remain necessary.

| Kernel | Inner AW | Inner W | Destination RFO | RFO data beats | Total outer AR |
|---|---:|---:|---:|---:|---:|
| SET | 512 / 64 | 512 / 256 | 64 / 0 | 512 / 0 | 82 / 19 |
| COPY | 512 / 64 | 512 / 256 | 64 / 0 | 512 / 0 | 151 / 86 |
| ZERO | 512 / 64 | 512 / 256 | 64 / 0 | 512 / 0 | 82 / 19 |

All 192 destination RFOs disappeared. Each complete write uses one AW and
four 128-bit beats. Both `default` configurations bypass L2 and had zero
destination reads before and after. A separate W4-L2 RV64 run with
`-DRAPT_MEM_DATA_W=64` took 4409, 6191 and 3580 cycles. L2 coalesced
512 scalar writes per kernel with zero destination RFOs. CoreMark
retired in 319212 cycles at 2.02459 IPC.

## Integration and coherent DMA

The L1D update slot holds the data and sector mask for either a wide refill
or an aligned resident vector pair. A word-only refill selects its addressed
AXI lane even at offset eight. Paired writes dirty both sectors and a partial
hit retries without writing. The RV64 64-bit bus override keeps paired cache
hits. RV32 keeps scalar sectors.

The cluster uses the configured memory width. Board DDR, NIC, local block,
RQIO and blitter ports stay at XLEN. The adapter splits wide external
transfers and steers narrow lanes. The cluster DMA requester now buffers
one aligned cacheable 64-byte INCR burst before taking ownership on the
non-inclusive RV64 write-back L2 with a 128-bit bus. It probes and drains
dirty data before sending the line. Byte strobes reach L2 so masked lines
retain uncovered bytes. Other bursts keep their word path.

The four-master test exercises a 512-byte fill and a VirtIO sector read.
It checks all data, four DMA IDs, IRQs 15/16 and acknowledgements. The
first half of the fill starts dirty. The final 256 bytes start cold.
These counters cover that cold region before CPU readback.

| Local blitter, W4-L2 | Inner AW | Complete 4 x 128-bit bursts | Outer AR |
|---|---:|---:|---:|
| RV64, combined before DMA packing | 32 | 0 | 4 |
| RV64, final | 4 | 4 | 0 |
| RV32, final | 64 | 0 | 4 |

The original `io-coherent-dma-local` targets disable L2. Both XLENs also
ran the new `io-coherent-dma-local-l2` targets. The burst-level regression
covers sparse strobes, W and B stalls, RAM errors and malformed WLAST.

## Pre-layout STA

On Nangate45, the merged default path started at the branch issue queue
valid bit `iq_valid[7]` and ended at `branch_wake[3729]` (7.394 ns).
The W4 path started at `iq_valid[1]` and ended at the vector operand
register `row_a_hi_q[52]` (7.740 ns).

For one or two selections, `rapt_rank_select` calculates the available
capacity in parallel with its binary index tree. Each node tests how
many entries its children can supply. The default path now ends at
`u_muldiv.m0_mb2_q[2]` (7.083 ns). The change recovered 5.95 MHz on
Nangate45 and 6.52 MHz on ASAP7. It added no state and changed no
measured cycles or IPC. Extending the capacity tree to four slots
reduced the W4 estimates to 126.28 MHz and 219.16 MHz.

A second experiment used unary counts in both the capacity and prefix
trees. This reached 124.89 MHz on default and 127.13 MHz on W4 with
Nangate45. On ASAP7 it reached 233.28 and 217.63 MHz respectively.
All four estimates were below the selected implementation. W4 keeps
the original selector. Its optimized Yosys Verilog matches the merge
byte for byte. Both final backend Fmax estimates remain below base.

| Preset | PDK | Merged MHz | Final MHz | Recovery | Selector area impact on backend |
|---|---|---:|---:|---:|---:|
| default | nangate45 | 135.24 | 141.19 | +5.95 MHz | -0.002% |
| default | asap7 | 227.75 | 234.27 | +6.52 MHz | +0.054% |
| default-w4 | nangate45 | 129.20 | 129.20 | +0.00 MHz | +0.000% |
| default-w4 | asap7 | 227.58 | 227.58 | +0.00 MHz | +0.000% |

### Base and final block measurements

The main area cost is the W4 VPU, up 27.97% on Nangate45 and 21.14%
on ASAP7. VPU Fmax improves on both libraries. The Nangate45 memory
estimates remain 1.93% below base on `default` and 2.53% below on
`default-w4`. All 100 MHz setup checks pass.

| Preset | PDK | Block | MHz | WNS at 100 MHz (ns) | Area (um^2) | Area change |
|---|---|---|---:|---:|---:|---:|
| default | nangate45 | vpu | 152.29 / 169.81 | +3.427 / +3.650 | 234072 / 270386 | +15.51% |
| default | nangate45 | l2 | 379.37 / 483.15 | +5.528 / +5.333 | 371074 / 380047 | +2.42% |
| default | nangate45 | memory | 147.89 / 145.04 | +1.943 / +1.863 | 1857636 / 1862042 | +0.24% |
| default | nangate45 | backend | 153.92 / 141.19 | +2.401 / +2.439 | 1350529 / 1385481 | +2.59% |
| default | asap7 | vpu | 237.66 / 239.26 | +5.238 / +4.434 | 28033 / 31143 | +11.09% |
| default | asap7 | l2 | 688.34 / 685.76 | +5.675 / +5.567 | 295193 / 295874 | +0.23% |
| default | asap7 | memory | 240.57 / 242.06 | +3.506 / +3.521 | 1210568 / 1211121 | +0.05% |
| default | asap7 | backend | 243.80 / 234.27 | +3.860 / +3.799 | 118997 / 122288 | +2.77% |
| default-w4 | nangate45 | vpu | 149.31 / 157.88 | +2.642 / +3.528 | 273116 / 349516 | +27.97% |
| default-w4 | nangate45 | l2 | 379.37 / 450.97 | +5.528 / +5.408 | 371074 / 377806 | +1.81% |
| default-w4 | nangate45 | memory | 152.84 / 148.97 | +2.074 / +1.972 | 1890067 / 1892196 | +0.11% |
| default-w4 | nangate45 | backend | 137.23 / 129.20 | +2.505 / +2.260 | 1786902 / 1866499 | +4.45% |
| default-w4 | asap7 | vpu | 226.10 / 242.51 | +4.462 / +4.557 | 31227 / 37830 | +21.14% |
| default-w4 | asap7 | l2 | 688.34 / 673.55 | +5.675 / +5.630 | 295193 / 295656 | +0.16% |
| default-w4 | asap7 | memory | 239.86 / 243.71 | +3.499 / +3.538 | 1213016 / 1213374 | +0.03% |
| default-w4 | asap7 | backend | 234.50 / 227.58 | +3.767 / +3.779 | 156128 / 162633 | +4.17% |
| default-w4-l2 | nangate45 | l2 | 258.81 / 261.64 | +4.142 / +4.355 | 10072294 / 10113954 | +0.41% |
| default-w4-l2 | asap7 | l2 | 375.83 / 372.37 | +4.858 / +4.835 | 9763503 / 9808412 | +0.46% |

The scalar refill mux steers only the selected XLEN lane. Compared
with steering the entire update bus, Nangate45 memory Fmax
rose from 142.22 to 145.04 MHz on `default` and from 138.11 to
148.97 MHz on W4. ASAP7 fell from 248.77 to 242.06 MHz and from
244.18 to 243.71 MHz. W4 already carries one word per beat, so
its change reflects mapping sensitivity. The final Nangate45 paths
run from LSU write valid to writeback pending. SAT checks confirmed
the same scalar payload and the same data on every enabled beat
update for all four combinations of XLEN, bus and update width.

The figures use RV64, Yosys 0.72+113 with slang and OpenSTA 3.0.1.
Each 100 MHz mapping uses 20% input and output delays and 5 fF output loads.
Fmax is the clock frequency at zero setup slack on that mapping with
the same fractional delays. WNS is worst setup slack at 100 MHz. Area includes the flow's
abstract Sky130 SRAM models. Blocks overlap and their areas cannot be added.
The timing estimates exclude routed interconnect.

Both `default` and `default-w4` need `-DRAPT_L2_EN` to time an active
standalone L2. These tests use the preset 16 KiB direct-mapped geometry. The last
two rows use the 512 KiB eight-way KU15P configuration with `-GInclusive=0`.
RV64 `default` and `default-w4-l2` select the wide bus. `default-w4`
retains a 64-bit bus. Backend runs use `SYNTH_GENERIC_ABC=0 SYNTH_SHARE=0`
as in Pass 1B. The other blocks use the standard flow.

## FPGA placement and timing signoff

Both density branches use `place_design -directive Explore`. The build
queries the worst setup path while the placement margin is still applied
(0.50 ns on the tested KU15P and 0.30 ns on KU5P). It logs slack and the
selected effort. Missing, invalid or non-finite slack stops the build.

| Post-place WNS | Post-place physical optimization |
|---|---|
| At least +0.20 ns | Skip |
| From -0.15 ns through less than +0.20 ns | Explore |
| Below -0.15 ns | AggressiveExplore |

The tested KU15P configuration previously ran `ExtraPostPlacementOpt`
and `AggressiveExplore` unconditionally. With at least 0.20 ns of setup
slack, the build skips both. Route margins, DDR skew repair, setup and
hold cleanup, two reroute attempts and the final
`timing.pass` criteria are unchanged. Tcl command stubs exercise the
thresholds and errors in both branches. Vivado was never run here.
Routed timing and wall-clock savings against the reported 1 h 58 min
remain unmeasured.

## Verification

| Gate | Result |
|---|---|
| Native SV, structure, macros and registry | PASS, 353 native sources, 26 presets and 811 registered checks validated |
| All-file format, memory map and host blitter | PASS, including `test_rapt_blitter.c` built with warnings as errors |
| Packed `sta-check` | PASS on RV64 default and eight extra preset and width combinations |
| Public tree | PASS, zero findings for the index and outgoing changes. No private denylist patterns were installed |
| Board lint and peripheral wrappers | PASS, both boards. Slang treated vendor primitives and generated DDR and AXI bridge IP as black boxes |
| FPGA bus and peripherals | PASS, nine benches each on KU15P and KU5P RV64, plus KU5P RV32 |
| Firmware and interfaces | PASS, DDR boot and payload on both boards, KU5P software and watchdog warm reboot, sampling bridge and window, xSPI |
| Python | PASS, 26 FPGA tools, 21 distro, 4 netboot and 26 image boot tests |
| CM005 and portal | PASS, 37 CM005 tests and 14 portal extraction tests |
| Directed RTL | PASS, 66 distinct targets including vector pair, segmented gather, VIQ chaining, dispatch, L1D, L2, DMA and dual-hart SMP coherence and atomics |
| L2 combined fuzz | PASS, five million cycles, eight live MSHRs, zero scoreboard errors |
| Verilator and NEMU | PASS, three base and final profile pairs plus the RV64 narrow control. 21 cases per RV64 build, 20 per RV32 (cache48 is RV64 only), 145 runs in total |
| `small` compatibility | PASS, all 13 memory and CoreMark runs per XLEN matched the base cycle counts and every observed AXI event |
| L1D formal | PASS, 100 bank mappings with proof and cover, seven negative controls and four refill payload equivalence checks |
| Selector equivalence | PASS, seven independent reference cases and 80 SAT comparisons with the merged selector |
| Block STA | PASS, all 36 base and final mappings have positive setup slack at 100 MHz |

The KU15P simulation used 50 MHz, DDR, `default-w4-l2` and
`WITH_2D_BLITTER=1 WITH_LOCAL_VBLK=1 CM005_BRIDGE=1 CM005_ETHERNET=1 QEMU_BRIDGE=1`.
KU5P used `rv64-default-ddr-50MHz`. The boot benches use the UART and
modeled DDR. Slang reported four warnings on KU15P and five on KU5P
for literals and shifts during top-level elaboration. Separate local DMA cases
drive the four masters. Peripheral tests include
`tb_soc_bus`, `tb_axi4_dma_arb`, `tb_2d_blitter`,
`tb_virtio_mmio_blk`, VirtIO net, RQIO, UART, RTC and watchdog.
The combined L2 fuzzer ran profile 7 on RV64/128 for one million cycles
each with seeds 107, 109, 113, 127 and 137.

The extra `small` runs used the same images as `default`. A separate
trace check accounted for ZERO's 64-byte INCR bursts (16 beats on RV32
and eight on RV64). The main benchmark checker expects scalar narrow
writes. Both versions of `small` took 1493345 cycles for RV32 CoreMark and
1683759 cycles for RV64.

All 359 tracked native SV files and headers under RTL directories fit
1,500 lines. The longest is `rtl/rapt_pkg.sv` at 1,499. Added SV lines are
ASCII and fit 100 columns. The supplied ignored 5,068-line generated
decoder was left untouched.

Strict Verilator lint still exits on inherited warnings. All nine
nonfatal builds passed. Matching the strict diagnostics by file, warning
type, message and multiplicity after removing line numbers and path
prefixes found **zero additions**.

| Preset | RV32 base / final | RV64 base / final |
|---|---:|---:|
| default | 234 / 229 | 239 / 234 |
| default-w4 | 228 / 228 | 233 / 233 |
| default-w4-l2 | 374 / 369 | 379 / 371 |
| small | 306 / 305 | 307 / 306 |
| default-w4-l2, 64-bit override | - | 379 / 371 |

### Reproduction

Source `env.sh` first. Use the supplied decoder (`CHISEL_DECODER_SRCS=`),
Verilator 5.055 with assertions, one simulation thread, `DIFFTEST=1`
and `-DRAPT_AXI_OBSERVE`. Use identical guest images per ISA. The
[framebuffer and stream commands](./p0-mem-combined.md#reproduction-notes)
and [vector commands](./rvv_pass1b.md#reproduction-notes) apply here.
The images used RISC-V GCC 14.2.0 and AM kernels at `60bdb4588571`.
The [STA recipe](./p0-m6-bus128.md#reproduction) uses
`verification/performance/mem_bus_sta.mk`. Omit the external plugin load
when slang is built into Yosys. The optimized Yosys Verilog without source
attributes matched byte for byte between the timed blocks and the final
RTL across the nine block and preset combinations.
