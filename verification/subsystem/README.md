# FE, BE and MEM trace experiments

These test tops use the production `rapt_frontend`, `rapt_backend`,
`rapt_memory` and `rapt_l2_subsystem` instances. The BE/MEM data fixtures connect
private L1 memory to the cluster L2 subsystem through `l2_client_if`; that
subsystem supplies their external AXI port even when its cache is disabled.
These simulation environments are separate from production RTL and module synthesis tops.

## Integrated vector programs

`vector-system-smoke` runs the integration, device, page, read-restart and FOF
suites, plus the split-beat fault suite on RV32. They share a whole-core AXI
harness and `vector_programs.py`. The programs cover compiled
integer/FP32/FP64 code, VS/CSR traps, context save/restore, MMU/PMP faults,
interrupts, indexed/segment memory, restart/FOF and non-idempotent device effects.
Device and page suites include negative controls that must fail when the
expected fault or side-effect accounting is removed. RV32 additionally exercises
split 64-bit elements and second-beat faults.

```sh
make -C verification/subsystem vector-system-smoke \
  CONFIG=default XLEN=64 BUILD_DIR=/tmp/vector-system
make -C verification/subsystem vector-disabled-smoke CONFIG=default XLEN=32 \
  VECTOR_DEFINES=RAPT_NO_VPU BUILD_DIR=/tmp/vector-scalar
python3 verification/subsystem/vector_programs.py catalog \
  --output /tmp/vector-catalog.S --success-code 0
make -C verification/subsystem vector-catalog-diff CONFIG=default XLEN=64 \
  BUILD_DIR=/tmp/vector-catalog
```

Repeat with both XLEN modes and each selected preset. The normal targets use
the preset's default V setting. `VECTOR_DEFINES=RAPT_V_EXTENSION` explicitly
enables a smaller F/D-capable preset. `vector-disabled-smoke` checks the MISA
advertisement and illegal-instruction behavior of a scalar build. The `catalog`
generator emits the baseline opcode/SEW/mask/segment/restart matrix and a JSON
manifest. `vector-catalog-diff` compiles and runs it with an existing NPC/NEMU
build to compare all vector registers and CSRs. Override `VECTOR_NPC` and
`VECTOR_REFERENCE` for isolated builds. The VPU/Spike suites cover additional
operand geometry and numerical cases.

`vector-pair-diff` exercises adjacent load and store sectors, fallback and
ordering. Its stream program reports warm `rdcycle` windows in hexadecimal.
It checks e32 m4 unordered sum and reversed e8/e32 m4 gathers alongside
memory and segment operations. See [Pass 1B](../../docs/rvv_pass1b.md)
for the measurement windows and full-core comparisons.

`vector-gather-diff` runs `vrgather.vv` and `vrgatherei16.vv` on an existing
NPC/NEMU build with vector comparison enabled. The eight independent programs
cover e8 through e64, mf8 through m8, both mask modes, all four tail and mask
policies, short and zero VL, restart, and out-of-range indices. Each XLEN runs
2,064 legal gathers and checks 104 expected illegal instructions, including
e8,m8 for `vrgatherei16.vv` where the index group would need 16 registers.

```sh
for xlen in 32 64; do
  make -C verification/subsystem -j8 vector-gather-diff CONFIG=default-w4 \
    XLEN="$xlen" RISCV_CC=riscv64-elf-gcc RISCV_OBJCOPY=riscv64-elf-objcopy
done
```

For command latency, run the `verilator-vpu-seg-gather-rv32` and
`verilator-vpu-seg-gather-rv64` targets in `verification` with
`XSIM_RAPT_CONFIG=default-w4`. Each `GATHER` line measures a full-length,
unmasked gather with in-range indices from command acceptance through response.

`verilator-chip-xspi-vector-rv32` and `verilator-chip-xspi-vector-rv64` in
`verification/Makefile` check error propagation and restart through the chip's
serial link. Use `XSIM_RAPT_CONFIG=default`, `XSPI_VECTOR_ACCESS=load|store`,
and `XSPI_VECTOR_EXTRA=+XSPI_SLVERR` to select the operation and error response.
Omitting `XSPI_VECTOR_EXTRA` injects DECERR.

External write errors must be injected before the memory hierarchy acknowledges
the write. The restart payloads inject write errors on the SRAM path, which
bypasses write-back L2. Any subsequent DRAM B error is a platform error.

## Trace source

NEMU records `PC expanded_instruction actual_next_PC` in `.inst` and
`instruction_index PC r|w virtual_address size_bytes value` in `.mem` when
`RAPT_SUBSYSTEM_TRACE_PREFIX` is set. A load's value is logged after a
successful read, and a store is logged after a successful write. The test tops
read the original instruction bytes from the
same raw image, because NEMU expands compressed instructions in its decode
record. Keep an image and its two trace files together. The NEMU ROM trampoline
is skipped by the test tops; the measured window begins at the first program
instruction in PMEM. The trace is a dynamic program-order record, not a
cycle-accurate RTL transaction schedule.

For the installed bare-metal RV32 CoreMark image:

```sh
make -C verification/subsystem trace TRACE_INSTS=20000
make -C verification/subsystem fe
make -C verification/subsystem be BE_ARGS='+MAX_INSTS=2000'
make -C verification/subsystem mem MEM_ARGS='+MAX_INSTS=2000 +MAX_MEM=1000'
make -C verification/subsystem structure XLEN=32
```

`trace` requires a current `nemu/build/riscv32-nemu-interpreter` built from this
tree. Its recipe changes into `nemu/` because NEMU loads Capstone from a
relative path. The binary can be rebuilt with the repository's normal NEMU
setup/build target. The generated files and Verilator objects are under
`verification/build/subsystem/`; override `BUILD_DIR` and `TRACE_PREFIX` for
independent configurations.

For the available bare-metal Embench CRC32 image, set both variables on all
commands:

```sh
make -C verification/subsystem trace \
  IMG=../../app/build/rv32/embench-baremetal/crc32/crc32.bin \
  TRACE_PREFIX=../build/subsystem/embench-crc32-rv32 \
  TRACE_INSTS=20000
```

Paths supplied through `IMG` and `TRACE_PREFIX` are resolved from
`verification/subsystem/`. Pass the matching values to `fe`, `be` and `mem`.

## What each top measures

| Target | DUT and environment | Main counters | Interpretation |
| --- | --- | --- | --- |
| `fe` | Real FE, image-backed ideal L1I response, `valid/ready` sink, delayed NEMU control-flow feedback | Correct decoded uops/cycle, width loss, redirects and stall cycles | Fetch/decode delivery under the stated feedback delay and sink width; the branch feedback is an approximation of BE commit/recovery |
| `bpu` | The same real FE replay, with BPU observations before and after IDU repair | Conditional direction accuracy, primary/auxiliary split, target misses, per-PC hotspots, FE cycles | Prediction quality under the stated packet width and feedback delay; the result is not full-core IPC |
| `be` | Real BE, real RTL decoder fed with traced instructions and actual next PC, real memory composition as a data fixture | Committed IPC, admission stalls, load/store and AXI activity | BE throughput with an oracle frontend; the memory fixture is included in functional simulation, not BE-only PPA |
| `mem` | Real memory composition, program-order I and D trace request agents, image-backed AXI slave | Accepted I/D requests/cycle, useful D bytes, AXI beats and bytes/cycle | Closed-loop service rate for the replayed request mix; the D agent holds only one outstanding trace request, so this rate is not saturated D bandwidth |

`fe` accepts `FE_ARGS='+SINK_WIDTH=1 +FETCH_GAP=2 +FEEDBACK_DELAY=4'`;
`be` accepts `BE_ARGS='+FEED_WIDTH=1 +MAX_INSTS=2000'`; `mem` accepts
`MEM_ARGS='+MAX_INSTS=2000 +MAX_MEM=1000'`. `MAX_CYCLES` is available on all
three. The MEM top normally takes only data accesses belonging to its selected
instruction window; `+MAX_MEM` caps that count. `+INDEPENDENT` turns off
instruction-to-data gating for a saturation experiment. Run matched image/trace
windows when comparing width or latency knobs.

## BPU accuracy experiment

Run `trace` once for each image/XLEN, then reuse the exact image and `.inst`
file for each candidate. For example, to compare the RV64 default frontend
with a registered fetch response:

```sh
make -C verification/subsystem bpu XLEN=64 CONFIG=default \
  BUILD_DIR=/tmp/bpu-base EXTRA_DEFINES=-DRAPT_FETCH_RESPONSE_STAGE=1 \
  TRACE_PREFIX=/absolute/path/to/coremark-rv64-100k \
  FE_ARGS='+SINK_WIDTH=2 +FEEDBACK_DELAY=4'
make -C verification/subsystem bpu XLEN=64 CONFIG=default \
  BUILD_DIR=/tmp/bpu-hash TRACE_PREFIX=/absolute/path/to/coremark-rv64-100k \
  FE_ARGS='+SINK_WIDTH=2 +FEEDBACK_DELAY=4' \
  BPU_BASELINE=/tmp/bpu-base/bpu/summary.json
```

Set `IMG` to the image that produced the trace if it is not the default
CoreMark image. `summary.json` records image/trace/executable hashes, config,
defines, replay settings, raw counts, accuracies, MPKI and baseline deltas.
`events.csv` supports per-PC hotspots. All three subsystem builds track the
config, XLEN, `EXTRA_DEFINES`, compiler path and shared headers;
separate `BUILD_DIR` values keep A/B outputs easy to inspect. The `structure`
target also forwards `EXTRA_DEFINES`. Run
`python3 verification/scripts/test_sta.py SubsystemBuildCacheTest` from the repository root
to check rebuild behavior without compiling RTL.

The denominator is every accepted, trace-matched control instruction. A
conditional's `raw_miss` compares the IFU prediction before IDU repair with
the actual next PC; direction and target misses are separated. Primary means
the packet's first branch uses the primary predictor; auxiliary identifies a
non-first conditional query. With the current default TAGE selection, this
query uses the same TAGE tables, not a separate bimodal/gshare chooser.
Direct jumps in the raw count
can use an IFU static immediate rather than a BPU table, and returns may be
repaired by IDU's RAS. The `final_miss` in the event CSV is after IDU repair.
Prediction and feedback are causally ordered: the trace supplies an outcome
only after the instruction reaches the test sink, then waits the configured
feedback delay. Wrong-path instruction bytes come from the image. L1I is
ideal, backend recovery is approximated, and no RTL predictor state or port
is added by this instrumentation.

For width scaling, run `CONFIG=default-w4` or `default-w8` and set
`SINK_WIDTH` to 4 or 8. A 16-wide FE stress run can use
`CONFIG=default-w8 EXTRA_DEFINES=-DRAPT_DECODE_WIDTH=16` and
`SINK_WIDTH=16`; this does not create a 16-wide fetch interface or backend.
`check_trace.py` reports width-only and 6/8-halfword-window packet bounds for
2, 4, 8 and 16 slots. These legacy estimates assume one packet per cycle,
cut at the first control instruction and omit cache, prediction and pipeline
delays. The current IFU permits ordinary instructions after a predicted-not-taken
branch; the legacy figures therefore are not strict current-RTL throughput
bounds. The IFU has one primary plus at most one auxiliary conditional query
per packet. Its wide fetch window contains eight halfwords, so a larger decode
width alone does not add fetch bytes. Record the source revision, configuration
and trace metadata with each measurement.

## Other FE and MEM metrics

`+HOT_BANDWIDTH +HOT_CYCLES=20000` continuously presents two cacheable D
reads to one fixed PMEM address on the A and B channels. It checks that both
ports return the same data and reports their combined accepted requests per
cycle. The mode tests the hot-hit read path and does not represent CoreMark's
address mix, store traffic, or external AXI bandwidth. The normal trace mode
also reports D inter-completion spans; with `+INDEPENDENT` and a D-only run
these are per-operation service latencies, while coupled replay includes
instruction-to-data gating time.
`width_loss` is `1 - useful_instructions / (cycles * configured_width)`;
finite startup, branches and serial instructions contribute to it. Stall
counters may overlap and must not be summed into a partition of the loss.
The trace metadata also gives `optimistic_fe_packet_bound` for widths 2, 4, 8
and 16, plus `window_limited_fe_packet_bound` for six and eight halfwords.
The field names are retained for compatibility. Their model assumes at most
one packet per cycle, ends at a branch/jump and starts a new packet for a
non-first-slot JALR. It omits serial boundaries, cache, prediction, feedback
and pipeline costs, and does not model current not-taken-branch followers.

The MEM top retains aligned, supported-size PMEM accesses and reports skipped
events. Its load responses are checked against NEMU's recorded values; a
scenario with nonzero skipped accesses is only representative of the retained
traffic. The BE top checks each retired PC and next PC against the dynamic
trace. A mismatch fails the run rather than silently measuring another path.
For an L2-enabled preset, external AXI IDs are remapped by L2, so the MEM top
reports only aggregate external AXI traffic. A finite write-back run may leave
dirty data in cache and show zero external write bytes.

These rates are not CoreMark scores or full-core IPC. Use the complete RV32 and
RV64 RTL runs for those claims, and compare the module rates with the existing
PMU's fetch, retirement, miss, and stall counters.

Archive per-run measurements and logs outside the source tree. Include source
provenance, configuration, traffic splits and limitations when reporting results.

## PPA boundary

The independent synthesis tops live in `synth`: `rapt_frontend`,
`rapt_backend_syn_top`, `rapt_memory` and `rapt_l2_subsystem`. The `memory`
scope ends at `l2_client_if`; `l2_subsystem` contains AXI and optional L2 storage.
The testbench stimulus, decoder
feeder and AXI image model are outside that PPA boundary. For example:

```sh
for module in frontend backend memory l2_subsystem; do
  make -C synth/yosys structure-check MODULE=$module RAPT_CONFIG=default
done
make -C synth ppa-all MODULES_TO_RUN='frontend backend memory l2_subsystem' \
  RAPT_CONFIG=default PDK=nangate45 CLK_FREQ_MHZ=50 SRAM_MODE=macro
```

Use the same configuration, XLEN, SRAM model and constraints for comparisons.
Module-level standalone timing does not cover paths that cross module boundaries;
use full-core STA for a final timing claim. Macro-mode ASIC synthesis uses
abstract SRAM models, while FPGA OOC estimates use behavioral memories.
