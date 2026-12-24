# P0 synthesis timing and KU5P fit

KU15P passed the 50 MHz setup and 360,000 LUT gates. The timing changes kept measured
IPC within 0.008% at matched settings. The lean default misses the 1% target against
the wider Pass 2 default. Both boards still need placement and routing.

## KU15P synthesis at 50 MHz

The comparison uses RV64 `default-w4-l2`, DDR, CM005 Ethernet, debug, the QEMU bridge,
blitter and local VirtIO block device. Vivado 2026.1 ran synthesis only. The reference is
`ku15p-hd/rv64-default-w4-l2-ddr-50MHz-b95c6cf5d4`.

| Metric | Reference | Revised |
|---|---:|---:|
| CLB LUTs, budget 360,000 | 357,019 | 358,979 |
| Worst `clk_raw` setup slack, ns | -5.015 | +1.528 |
| Worst 20 ns setup slack, ns | -5.015 | +5.387 |
| Logic levels on that path | 99 | 59 |
| Endpoints with at least 60 levels | 29,976 | 0 |
| Maximum levels in endpoint sweep | 101 | 59 |

All ten worst reference paths launched at VIQ head bit 0 and reached VLSU staging enables
for bits 0 and 10 through 18. Vivado estimated 5.394 ns of logic and 19.342 ns of routing.
The path crossed retirement, CSR/PMP, translation, L1D and the vector memory response.

The revised top ten start with `cm005_bridge/FDPE_2` to `FDPE_3`, a zero-level
path under a 2 ns max-delay constraint. L1I FDIP tail bit 1 launches the next nine.
Three paths end at RAS top indices (14.419 ns, 59 levels, +5.387 ns). Six reach ITT
forwarding enables (14.301 ns, 58 levels, +5.420 ns). The 20 ns paths exceed the +2 ns
goal. Overall slack falls short of +2 ns and logic depth exceeds the 35-level goal.

Between the original endpoints, VIQ `head_q[0]` and the `staged_word_q[0]` enable,
the remaining path stays inside the VPU. It traverses 43 levels in 10.382 ns
(1.882 ns logic and 8.500 ns routing), with +9.339 ns slack. Targeted checks
from the VIQ head registers returned no paths to CSR or L1D registers. The live
fixed-point interlock and permission checks remain. The longest paths from the
VM bridge and L1D have 56 and 52 levels respectively.

Vivado returned 497,619 paths before and 497,801 after in a worst-per-endpoint
`clk_raw` max-delay sweep. A second scan of the revised design requested up to ten
paths per endpoint across the worst 100,000. It also peaked at 59. Both sweeps
sample paths by slack. They do not enumerate every logic cone. No clock constraints
changed.

## RTL changes

- Sample vector idleness and same-cycle authorization together at the memory drain.
  Keep the live fixed-point interlock through the last sticky `vxsat` update.
- Cancel the speculative VIQ suffix on the same recovery redirect as its producers.
  Kill FP ownership immediately and clear the private arithmetic pipeline in idle.
- Select the L1D port and address from the registered pair descriptor. A PMP update,
  invalidation or response stall still prevents the next paired read from issuing.
- Use registered prefetch candidates for L1D tag selection. Gate issue on current
  permissions. Check queued victims directly on hits and select maintenance tags early.
- Prefetch the next store operand into the element port while the current beat waits.
  Only a successful matching response advances the cursor. Drain unused reads on replay
  or fault. Select VRF reads independently of load response data.
- Prepare resident IOQ sources, FP row addresses and multiplier operands before grants.
  Keep recovery preservation out of dispatch selection. Split the signed fetch target
  calculation and separate L1I payload selection from bypass permission checks.
- Predecode branch legality per halfword. Compare loop tags after the synchronous
  read using pre-training values. Stage FDIP duplicate checks in the free tail slot
  while preserving next-cycle access for a newly accepted target.

## Board policy

RV64 `default` keeps RVV and uses one VIQ entry and a 64-bit memory bus. It disables paired
VLSU transfers, wide FP, segment transpose, row gather and chaining. Both RV64 W4 presets
enable those five features with four VIQ entries and a 128-bit bus. Plain W4 previously
inherited 64 bits. RV32 retains its 32-bit bus.

Both W4 presets and KU5P RV64 default builds use high-density synthesis. KU5P selects
`AreaOptimized_high`. Both boards use `Explore` placement. Dense designs skip physical
optimization after placement at WNS >= +0.20 ns and use one `Explore` pass below
that threshold.

The supplied KU5P route used 195,280 of 216,960 LUTs (90.01%, 16 LUTs above 90%).
The next routes must check KU5P utilization and 300 MHz MIG timing, KU15P congestion,
setup and hold. Post-synthesis estimates cannot establish routing closure.

KU15P retains the reference warnings about the conditional in `ddr4.xdc` and
in-context clock constraints. The synthesized checkpoint contains the DDR bridge but
no `pblock_ddr_bridge`. Vivado rejects the `if` at line 249 of the KU15P XDC.
The `clk_raw`, `mmcm_clkout0` and `rapt_debug_tck` clocks are present. As in the
reference, 265 pins lack a clock and 277 internal endpoints lack a max-delay
constraint. The latter are all in the MIG calibration XSDB slave or arbiter.
Check coverage and placement during implementation.

KU15P 333 MHz `mmcm_clkout0` setup slack is +0.523 ns. Estimated hold slack is
-0.150 ns on `clk_raw` and -0.249 ns on `mmcm_clkout0`.

## RV64 backend STA

| Mapping | WNS at 100 MHz, ns | Register path budget, ns | Fmax, MHz |
|---|---:|---:|---:|
| Default, Pass 2 RTL | +2.445 | 7.512 | 133.12 |
| Default, Pass 2 RTL with lean flags | +2.439 | 6.797 | 147.12 |
| Default, revised | +2.336 | 6.503 | 146.97 |
| W4, Pass 2 RTL | +2.038 | 7.962 | 125.59 |
| W4, Pass 2 RTL with 128-bit bus | +2.038 | 7.962 | 125.59 |
| W4, revised | +2.344 | 6.992 | 142.02 |

Default Fmax increased 10.4% with the lean preset. With matching flags it fell 0.11%
while the register path shortened 4.3%. A timer input path limits the revised
default frequency. W4 Fmax rose 13.1%. Its register path shortened 12.2%.
The W4 reference netlists were byte-identical at both bus widths. Their critical
path started in the branch issue queue and reached the VPU multiplier. The revised
W4 limit also starts at the timer input.

The RTL reference is `47a9cf56`. RV64 synthesis used Yosys 0.71+post with slang
and the Nangate45 library. OpenSTA 3.0.1 swept the 100 MHz mapping to zero setup
slack with 20% I/O delays and 5 fF output loads. The backend boundary excludes
L1D and FPGA interconnect.

## Full-core NEMU Difftest

Values are cycles for [Pass 2](p0-full-combined.md) / revised RTL. The six framebuffer
rows use guest counters at 0, 32 and 64 cycles of added read latency. Stream kernels
and two-iteration CoreMark use +12 cycles. The CoreMark runs measure IPC only.

| Workload | RV64 W4-L2 | RV64 default | RV32 default |
|---|---:|---:|---:|
| Pixman, 16 iterations | 3378 / 3378 | 3384 / 35364 | 7937 / 35389 |
| Pixman, 14 warm | 2884 / 2884 | 2898 / 30926 | 6902 / 30926 |
| AXPY, 31 added iterations | 2908 / 2908 | 2823 / 4230 | 7961 / 8495 |
| Linear, 0 | 17907 / 17907 | 13366 / 15044 | 29512 / 29512 |
| Linear, 32 | 24658 / 24658 | 21001 / 22250 | 34915 / 34915 |
| Linear, 64 | 33309 / 33309 | 27978 / 29800 | 43354 / 43354 |
| Four streams, 0 | 18132 / 18132 | 13330 / 15398 | 28666 / 28666 |
| Four streams, 32 | 22900 / 22900 | 21559 / 23927 | 38413 / 38413 |
| Four streams, 64 | 28269 / 28269 | 30673 / 33770 | 47574 / 47574 |
| SET | 3365 / 3365 | 1602 / 1860 | 3318 / 3318 |
| COPY | 4915 / 4915 | 2987 / 3386 | 5791 / 5791 |
| ZERO | 2541 / 2541 | 771 / 1027 | 1449 / 1449 |
| CoreMark | 318063 / 318088 | 400491 / 400620 | 390228 / 390228 |

W4-L2 stayed within 0.008% of Pass 2. Each lean default reproduced all 13 counts
from `47a9cf56` built with the same lean flags. Relative to the wider Pass 2 defaults,
the 1% goal fails for Pixman and AXPY on both ISAs and the RV64 memory kernels.
For the same work, 16-iteration Pixman IPC fell 90.43% on RV64 and 77.57% on RV32.
AXPY lost 33.26% and 6.29% respectively. RV64 memory throughput fell 5.61% to 24.93%.

Restoring the Pass 2 features on the revised RTL also reproduced all 13 Pass 2 counts
on both defaults. Those control builds used a two-entry VIQ, chaining, paired VLSU,
segment transpose, row gather and the 128-bit RV64 bus. Wide FP stayed off.

## Verification

- Stage 0 passed native SV, structure, macro, full formatting, STA elaboration,
  memory map and public-tree checks. Strict Verilator lint added no diagnostics in six
  RV32/RV64 preset comparisons. The strict target still exits on inherited warnings.
- 96 distinct directed cases passed across VIQ/VLSU, L1D, PMP, coherent DMA,
  rename, recovery and fetch. The VPU suites passed 350,341 RV64 and 349,737 RV32
  commands, plus targeted FP, multiply/divide and delayed-store regressions.
- Both FPGA board simulations passed, including blitter and VirtIO block tests.
  All 28 FPGA tools tests and 26 image boot tests passed.
- Standalone NEMU memory tests passed 2,279 cases. Induction and mutation tests
  passed for stale memory responses, VPU ownership and core-adapter control.
- A separate SAT check compared the extracted old and new FDIP queues for reset
  and inductive equivalence of occupancy, readiness, pointers and live payloads
  at PC width / sector offset combinations 32/4, 64/5 and 64/6.
- Full-core vector pair, retirement, fixed-point, first-use and stream Difftests passed.
  All stream readbacks passed. Timed runs had zero destination read-for-ownership
  traffic. CoreMark retired 646,274 RV64 or 620,466 RV32 instructions at CRC `0x72be`.

## Reproducing the measurements

To reproduce the board synthesis, set `BUILD_ROOT` to a fresh scratch directory.

```sh
source env.sh
export PATH="$PWD/fpga/litex/.venv/bin:$PATH"
make -C fpga/mlk-cu08-ku15p synth JOBS=16 BUILD_ROOT="$BUILD_ROOT" \
  XLEN=64 RAPT_CONFIG=default-w4-l2 MEMORY=ddr CLOCK_MHZ=50 \
  WITH_2D_BLITTER=1 WITH_LOCAL_VBLK=1 CM005_BRIDGE=1 CM005_ETHERNET=1 QEMU_BRIDGE=1
```

Open the resulting `synthesized.dcp` in Vivado and repeat the depth checks.

```tcl
set c [get_clocks clk_raw]
foreach {n k} {520000 1 100000 10} {
    set paths [get_timing_paths -from $c -to $c -delay_type max -max_paths $n -nworst $k]
    set deep 0
    set peak 0
    foreach p $paths {
        set depth [get_property LOGIC_LEVELS $p]
        if {$depth >= 60} {incr deep}
        if {$depth > $peak} {set peak $depth}
    }
    puts "[llength $paths] paths, $deep at 60 or more levels, maximum $peak"
    unset paths
}
```

For the Nangate45 sweep, set `preset` to `default` or `default-w4`.

```sh
make -j1 -C synth/yosys -f Makefile -f ../../verification/performance/mem_bus_sta.mk \
  mem-bus-fmax MODULE=backend PDK=nangate45 RAPT_CONFIG="$preset" \
  EXTRA_DEFINES=-DRAPT_RV64 PARALLEL_JOBS=1 CHISEL_DECODER_SRCS= \
  SYNTH_GENERIC_ABC=0 SYNTH_SHARE=0
```
