# Pass 1B RVV performance and timing

On RV64 `default-w4-l2`, Pixman improved from **243.5625 to 213.8125 cycles/iteration**
(1.139x). AXPY improved from **134.8065 to 117.6452** (1.146x). Both Nangate45
VPU targets pass with synchronous reset timed. Setup slack is
+0.778 ns at 150 MHz on `default` and +0.809 ns at 140 MHz on `default-w4`.

The baseline is `d489d3b4`. This pass integrates `d4befbf0`, `a19d5cdb`, `85395efa`
and `d8056895`. Measurements compare complete presets. In particular, the old
`default` had one VIQ entry and element-wise gather and segment transfers.

| Preset | RV64 VLSU bits | VIQ entries | Chaining, row gather, transpose | Wide FP and reduction tree |
| --- | ---: | ---: | --- | --- |
| `default` (KU5P) | 128 | 2 | On | Off |
| `default-w4`, `default-w4-l2` (KU15P) | 128 | 4 | On | On |
| `small` | V disabled | - | Off | Off |

`RAPT_VPU_FP_WIDE` selects four FP32 or two FP64 lanes and the VLEN 128 unordered
reduction tree. FP chaining also works with the compact lane. The paired port
requires RV64, two 64-bit banks, a compatible write-back cache and page-uniform
PMP. RV32 uses the 64-bit port. Multi-row gather reuses the 16-byte crossbar.
The `default-w4-cache` and `default-w4-l2-smp2` profiles also select wide FP.

The VIQ releases completed rows for multiply, fixed-point, segment and
unaligned operations. The final store read releases the source row. A counter
fences CSR access until all fast-committed saturation updates reach `vxsat`.
Difftest compares the pending sticky bit after that drain. FP preview keeps
results private until ROB authorization and discards them on cancellation or
a changed architectural snapshot.

## Full-core Verilator and NEMU

Each cell gives **base / combined cycles (speedup)**. Counts are exact. Speedup
is base divided by combined. All pairs used byte-identical benchmark images.

| Workload | Iterations or ops | RV64 default-w4-l2 | RV64 default | RV32 default |
| --- | ---: | ---: | ---: | ---: |
| Pixman SRC_OVER | 16 | 3897 / 3421 (1.139x) | 35364 / 3396 (10.413x) | 35389 / 7937 (4.459x) |
| Pixman warm | 14 | 3318 / 2884 (1.150x) | 30926 / 2898 (10.671x) | 30926 / 6902 (4.481x) |
| AXPY e32 m4 | 31 | 4179 / 3647 (1.146x) | 4230 / 3019 (1.401x) | 8495 / 7961 (1.067x) |
| vfredusum e32 m4 | 32 | 7153 / 1297 (5.515x) | 7153 / 7153 (1.000x) | 7153 / 7153 (1.000x) |
| vrgather.vv e8 m4 | 32 | 16557 / 749 (22.105x) | 16689 / 749 (22.282x) | 16691 / 749 (22.284x) |
| vrgather.vv e32 m4 | 32 | 4269 / 749 (5.700x) | 4401 / 749 (5.876x) | 4401 / 749 (5.876x) |
| vle32 m4 | 32 | 627 / 595 (1.054x) | 595 / 595 (1.000x) | 1777 / 1777 (1.000x) |
| vse32 m4 | 32 | 563 / 531 (1.060x) | 1555 / 531 (2.928x) | 3345 / 3345 (1.000x) |
| vle32 m8 | 32 | 979 / 851 (1.150x) | 947 / 851 (1.113x) | 3313 / 3313 (1.000x) |
| vse32 m8 | 32 | 819 / 787 (1.041x) | 2835 / 787 (3.602x) | 6417 / 6417 (1.000x) |
| vlseg4e8 m1 | 32 | 1139 / 1011 (1.127x) | 18609 / 1011 (18.407x) | 18611 / 3571 (5.212x) |
| vsseg4e8 m1 | 32 | 818 / 785 (1.042x) | 24785 / 785 (31.573x) | 24785 / 4817 (5.145x) |
| memcpy 512 B | 1 | 248 / 228 (1.088x) | 501 / 233 (2.150x) | 1265 / 1265 (1.000x) |

| Core | Pixman cycles/iter | AXPY 1 iter | AXPY 32 iters | AXPY cycles/added iter |
| --- | ---: | ---: | ---: | ---: |
| RV64 w4-l2 | 243.5625 / 213.8125 | 1310 / 1294 | 5489 / 4941 | 134.8065 / 117.6452 |
| RV64 default | 2210.2500 / 212.2500 | 229 / 186 | 4459 / 3205 | 136.4516 / 97.3871 |
| RV32 default | 2211.8125 / 496.0625 | 394 / 375 | 8889 / 8336 | 274.0323 / 256.8065 |

- [Pixman](../verification/performance/rvv_pixman.S) retires 38 instructions
  per 16 pixels. The full window covers 608 instructions. The warm window
  excludes the first and last iterations. Retirement signatures matched. A second run reproduced every cycle count.
- [AXPY](../verification/performance/rvv_fp128.S) loads x and y, computes
  `y += 2*x` and stores y for 16 FP32 values per iteration. Subtracting the
  one-iteration run from the 32-iteration run removes fixed startup cost while
  retaining address updates, branches and memory traffic.
- [Stream checks](../verification/subsystem/vector_pair.S) use the second
  invocation, with call, return and fence inside the cycle window. Reductions
  sum 16 exact ones from a zero seed. Gather reverses all indices. The copy
  uses four 128-byte groups. Compact FP retains sequential reduction latency.

## Reset to VRF SRAM

Nangate45 setup slack in ns at the **requested clocks**. The intermediate
build includes all four features and final preset choices before timing cleanup.
The reset check covers all 170 address, data, mask and enable pins on both
banks. MHz values use proportional I/O delays.

| Preset | MHz | Base reset | Merged reset | Final reset | Final worst slack | Merged / final MHz |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| default | 150 | +0.760311 | -0.506995 | +1.343232 | +0.777725 | 136.98 / 169.81 |
| default-w4 | 140 | +0.356239 | -0.149034 | +1.568325 | +0.808754 | 136.44 / 157.88 |

At fixed 2 ns I/O delays, the same cleanup took `default` from 127.55 to
157.47 MHz and `default-w4` from 127.17 to 154.51 MHz. Final mapped area
changed by -0.18% and +0.05% respectively versus the intermediate build.

The failing endpoints were bank 0 `din0[32]` and bank 1 `din0[24]`. The
dual-pipe arbiter now compares row hazards before the write mux. Reset clears
ownership and suppresses the final SRAM strobes. Skid payloads need no reset.
Launch addresses settle independently of issue-ready feedback. Per-lane shift
stages keep shift and saturation control local. Upper FP lanes omit the scalar
mux and the VLSU shares field address arithmetic. No pipeline stage or timing
exception was added. The worst reset paths now end at bank 0 `addr1[0]`
and bank 1 `addr1[3]`.
Both overall critical paths end at the FP divide/square-root remainder bit 52.

A second pass removed the VIQ payload selector. Both direct issue and FP
preview require the authorization pointer to equal the head. Selecting the
head unconditionally and using registered occupancy for the snapshot mux
keeps speculative kill and rewind off the payload path. An assertion checks
the pointer invariant.

## RV64 synthesis and static timing

All pairs are **base / combined**. Area is the mapped Liberty total including
the flow's Sky130 SRAM models. Compare area within a PDK. WNS is setup slack
at 100 MHz with 20% input and output delays and 5 fF loads. Scaled Fmax
maintains those percentages. Fixed Fmax retains 2 ns per I/O boundary.

| Preset | PDK | Block | Area (um^2) | Change | WNS (ns) | Scaled MHz | Fixed MHz | Est. mW |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| default | nangate45 | vpu | 234072.20 / 270385.99 | +15.51% | +3.4270 / +3.6496 | 152.29 / 169.81 | 152.14 / 157.47 | 16.591 / 19.351 |
| default | nangate45 | lsu | 153574.30 / 153384.64 | -0.12% | +2.5113 / +2.4525 | 145.75 / 144.21 | 133.53 / 132.49 | 12.069 / 12.044 |
| default | nangate45 | l1d | 636837.02 / 637645.66 | +0.13% | +1.8694 / +1.8601 | 145.26 / 144.93 | 122.99 / 122.85 | 28.050 / 28.104 |
| default | nangate45 | backend | 1350529.27 / 1385503.74 | +2.59% | +2.4015 / +2.3972 | 153.92 / 135.24 | 131.60 / 131.53 | 105.030 / 107.710 |
| default | asap7 | vpu | 28032.84 / 31143.00 | +11.09% | +5.2385 / +4.4340 | 237.66 / 239.26 | 210.02 / 179.66 | 2.484 / 2.919 |
| default | asap7 | lsu | 12708.31 / 12691.77 | -0.13% | +4.1981 / +4.1552 | 222.13 / 226.09 | 172.36 / 171.09 | 2.010 / 2.010 |
| default | asap7 | l1d | 316597.09 / 316615.50 | +0.01% | +3.5965 / +3.5948 | 249.63 / 249.46 | 156.16 / 156.12 | 4.802 / 4.814 |
| default | asap7 | backend | 118996.70 / 122222.96 | +2.71% | +3.8598 / +3.8182 | 243.80 / 227.75 | 162.86 / 161.76 | 17.120 / 17.593 |
| default-w4 | nangate45 | vpu | 273115.95 / 349516.20 | +27.97% | +2.6420 / +3.5279 | 149.31 / 157.88 | 135.91 / 154.51 | 19.671 / 25.101 |
| default-w4 | nangate45 | lsu | 169741.52 / 169678.74 | -0.04% | +2.5699 / +2.4363 | 147.33 / 143.79 | 134.59 / 132.21 | 13.215 / 13.240 |
| default-w4 | nangate45 | l1d | 654457.13 / 657444.84 | +0.46% | +1.8007 / +2.0523 | 142.88 / 151.99 | 121.96 / 125.82 | 29.541 / 29.686 |
| default-w4 | nangate45 | backend | 1786902.27 / 1866499.31 | +4.45% | +2.5046 / +2.2599 | 137.23 / 129.20 | 133.41 / 129.20 | 136.210 / 142.160 |
| default-w4 | asap7 | vpu | 31227.34 / 37830.03 | +21.14% | +4.4617 / +4.5575 | 226.10 / 242.51 | 180.56 / 183.74 | 2.995 / 3.785 |
| default-w4 | asap7 | lsu | 14091.58 / 14124.90 | +0.24% | +4.0715 / +4.2649 | 212.52 / 223.74 | 168.68 / 174.37 | 2.161 / 2.166 |
| default-w4 | asap7 | l1d | 318077.28 / 318127.19 | +0.02% | +3.5837 / +3.6386 | 248.32 / 254.09 | 155.85 / 157.20 | 5.095 / 5.107 |
| default-w4 | asap7 | backend | 156127.73 / 162633.11 | +4.17% | +3.7666 / +3.7786 | 234.50 / 227.58 | 160.43 / 160.74 | 22.005 / 22.824 |

For each path class, the limiting period is `T - slack / f`. The available
fraction `f` is 1 for register paths, 0.8 for one I/O boundary and 0.6 for
two. Scaled MHz is 1000 divided by the largest period in ns. Fixed MHz is
`1000 / (10 - WNS)`. The Nangate45 VPU was also timed directly at 150 and 140 MHz.
OpenSTA vectorless power uses 10% activity and 50% duty. Clock-tree and
SRAM internal power are absent from these estimates. These pre-layout
numbers cannot establish FPGA utilization, routed timing or workload power.

L1D area rose 0.01% to 0.46%. Absolute LSU area changes stayed below 0.25%.
The backend loses clock margin on both PDKs for `default`. The Nangate45 `default`
backend's limiting register path runs from `u_brq.iq_valid[7]` to
`branch_wake[3729]` (7.394 ns). At fixed I/O delay the timer interrupt path
sets almost the same limit in both builds. The ASAP7 `default` VPU also
loses fixed-I/O margin despite a small gain with proportional I/O delays.

On `default-w4`, the Nangate45 backend takes 7.740 ns from
`u_brq.iq_valid[1]` to a VALU `row_a_hi_q` operand register. The ASAP7
backend is limited by a reset-to-register path at proportional I/O delays.
Its longest register path runs from `u_brq.alloc_pool[6]` to the VRF
read address (4.353 ns). The standalone VPU targets do not establish
a clock for the complete backend.

## UltraScale+ resource estimates

Yosys mapped the same RV64 VPU top with the FPGA DSP and LUTRAM defines
set to 1, behavioral memories and `synth_xilinx -family xcup -flatten
-noiopad -noclkbuf`. The columns count LUT1 through LUT6, flip-flops, DSP48E2
and RAM32M16 cells. Fanout counts sink pins. Peak excludes clock, reset and
constants. These are routing indicators before packing or placement.

| Preset | Revision | LUTs | FFs | DSPs | RAM32M16 | Reset loads | Peak fanout |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| default | Base | 41926 | 7723 | 33 | 31 | 4479 | 1190 |
| default | Merged | 49547 | 9246 | 33 | 31 | 5969 | 1192 |
| default | Final | 49210 | 9246 | 33 | 31 | 5687 | 839 |
| default-w4 | Base | 48303 | 9948 | 33 | 31 | 6429 | 1179 |
| default-w4 | Merged | 60685 | 12247 | 49 | 36 | 6481 | 1118 |
| default-w4 | Final | 60570 | 12247 | 49 | 36 | 6200 | 743 |

The compact VPU keeps the baseline DSP count. It costs 7,284 more LUTs than
base. Timing cleanup removes 337 LUTs versus the initial merge and cuts peak
fanout by 29.6%. On the wide VPU, cleanup removes 115 LUTs and cuts
peak fanout by 33.5%. Wide FP adds 16 DSPs over the four-wide baseline.

## Verification

| Gate | Result |
| --- | --- |
| Native SV, RTL structure, configuration macros, all-file formatting, RV64 default sta-check | PASS |
| Nonfatal lint, RV32 and RV64 on default, default-w4 and default-w4-l2 | PASS, six builds |
| Strict lint delta | PASS, zero new warnings. Absolute strict lint still fails on existing warnings |
| Segmented gather, VIQ chaining, L1D vector pair and vector memory RTL | PASS on all three cores. Vector memory passed 760, 760 and 759 cases in table order |
| VPU leaf, top and FP chaining tests | PASS, 17 leaf checks per profile, 349737 RV32 and 350341 RV64 top commands, 13 FP overlap modes |
| LSU, L1D, SQ, IOQ and cache directed tests | PASS, 290 test and profile combinations plus 120 L1D configuration checks |
| VIQ BMC (16 steps) on/off and cover (18 steps) with chaining | PASS, nine tasks across the three cores |
| SRAM and L1D data formal | PASS, 120 SRAM cases and 12 L1D models with negative controls |
| VPU owner, core adapter, memory response ownership and isolation | PASS, including paired transfers, stale responses and mutation checks |
| vset, SQ commit, L1D prefetch, writeback, DMA and SMP probe formal | PASS, 24 tasks |
| IOQ ownership and store formal | PASS, six production models, 45 negative controls and 1,824 guard activation checks |
| IOQ rewind and overlap, SQ span equivalence | PASS |
| LSU forwarding and RVWMO | PASS, all 16 combinations of XLEN, queue size, read ports and narrow forwarding plus five negative controls |
| Backend integration, memory and precise store faults | PASS on all three cores, including the two-element prefix, trap address and `vstart=2` |
| AXI vector system tests | PASS, 51 cases on RV32 and 34 per RV64 preset plus negative controls |
| VPU-disabled AXI and RV32 RNP smoke | PASS |
| Four-byte PMP regions (NA4), Zvbb, Zvfhmin and Zvkt | PASS on all three cores. The extension profile issued and completed 3675 operations per core |
| FP divide and square-root control | PASS, 70-step BMC, induction and covers |
| Full-core NEMU Difftest | PASS on all three cores for Pixman, FP, paired memory, gather, retirement, first use, streams, loops and the instruction catalog |
| Nangate45 and ASAP7 STA | PASS, all 32 base and combined runs met 100 MHz. Both Nangate45 VPU target checks passed |

Strict warning counts (RV32, RV64) went from (234, 239) to (229, 234) on
`default`. They remained (228, 233) on `default-w4` and (374, 379) on
`default-w4-l2`. Comparison used warning text and multiplicity with paths
and source offsets normalized.

The directed fixtures preserve all three MSHR ID bits, model the L2
bufferable-write attribute, and count invalidation misses at L1D even when
L2 can supply the line. The AXI split-load test fences its
initialization stores so merged writes cannot hide the requested read fault.
The backend fixture samples trap metadata on writeback and checks the CSR
after the update. The L2 case targets SRAM so a PMEM hit cannot bypass the
fault injector. The formal observer preserves combinational sampling
for both speculative handoff guards and clocked sampling for all other checks.

The original extension test failed at case 607 on both revisions. It
expected exact widening to trap on `frm=5`. The [decoder](../rtl/core/backend/vpu/rapt_vpu_fp_decode.sv)
ignores `frm` for that operation. The test now verifies widening data and flags
for all eight encodings and checks the reserved-mode trap on narrowing.
Both revisions pass the updated profile. The standalone NEMU comparisons
retain the original reserved-mode cases.

### Additional standalone NEMU comparisons

The following checks still return failure. Per XLEN, every remaining mismatch
record also occurs on `d489d3b4`. These checks run separately from the
full-core tests above.

| Suite | Cases per XLEN | Base failures | Combined failures | Remaining differences |
| --- | ---: | ---: | ---: | --- |
| Integer VPU | 17149 | 40 | 39 | Scalar move restart, widening, narrowing and compress overlaps |
| FP transfer | 19298 | 75 | 75 | 47 reserved rounding modes, 24 scalar move restarts, four widening overlaps |
| Reduction unit | 696 | 73 | 73 | Widening reduction trap decisions |

The different-EEW `vrgatherei16` source overlap now traps as expected on both
XLENs. The compact FP checker uses NEMU's sequential sum. The RV64 wide check
also has the same 75 failures. Its 20 unordered sums differing from sequential
NEMU match a tree evaluated with NEMU `vfadd`, including exception flags.
The ALU, gather, mask operations, mask scan, move, mul/div, slide and vtype
leaf comparisons passed on both XLENs. The move fixture checks the previously
unconnected row-copy controls on both revisions.

## Reproduction notes

Source `env.sh` first. The runs used Verilator 5.055, the supplied decoder
RTL (`CHISEL_DECODER_SRCS=`), Yosys 0.72+113 with built-in slang and OpenSTA
3.0.1. Skip the separate slang plugin load when it is built in.
All 293 tracked RTL files fit the 1500-line limit. The supplied, ignored
CIRCT output `rtl/generated/rapt_idu_decoder.sv` has 5068 lines and was
left unchanged.

- Build each core with `make build-rv64 RAPT_CONFIG=default-w4-l2 DIFFTEST=1`,
  substituting the target and preset as needed. Use the same
  [loop driver](../verification/performance/rvv_loops.py) with `--pixman`
  and `--fp128` on both builds. Use the combined branch's
  `verification/subsystem` targets `vector-pair-diff` and `vector-gather-diff`
  with `VECTOR_NPC` and `VECTOR_REFERENCE` set to each simulator and its
  matching NEMU library.
- Run `make -C synth/yosys sta MODULE=vpu RAPT_CONFIG=default PDK=nangate45 EXTRA_DEFINES=-DRAPT_RV64`
  for each row. The data cache target is `l1d`. Both backend builds use
  `SYNTH_GENERIC_ABC=0 SYNTH_SHARE=0` and the standard final Liberty mapping.

- Retain the 100 MHz netlist and set `STA_PERIOD` to 6.666666667 or 7.142857143 ns.
  Apply the standard OpenSTA constraints, then report the worst path with

```tcl
set vrf_pins [get_pins -hierarchical -quiet {
  *u_vrf*g_bank*/din0* *u_vrf*g_bank*/csb* *u_vrf*g_bank*/web*
  *u_vrf*g_bank*/addr* *u_vrf*g_bank*/wmask*
}]
report_checks -from [get_ports reset] -to $vrf_pins -path_delay max -digits 6
```
