# Verification

Run commands from the repository root. `make -C verification help` lists supported
entry points and variables. Software payloads live in `app/tests/`; runners,
references and RTL testbenches live here. Keep results outside the source tree
when comparing revisions or configurations.

The [25-signal chip integration](../synth/configs/io25/README.md) has paired
`verilator-chip-io25-bus-rv32/rv64` peripheral checks and
`verilator-chip-io25-rv32/rv64` CPU/pad boot checks. Select an RV64-capable preset
for RV64, such as `XSIM_RAPT_CONFIG=small`; `chip32-small` is RV32-only.

## Quick start

```sh
make -C verification config-macro-check script-unittests
make -C verification verilator-directed-registry-check
make -C verification verilator-directed BUILD_DIR=/tmp/raptor-directed
make -C verification unit-fpu
```

Verilator module checks need a C++ compiler. Core programs additionally need the
RISC-V toolchain, generated decoders, a matching simulator, NEMU reference library
and MROM. Use `source env.sh`, `make verilog`, and the root `build-rv32` /
`build-rv64` targets to prepare those inputs. `make setup-rtl` provisions the main
RTL development dependencies.

## Maintained verification layers

| Layer | Entry point | Main coverage |
| --- | --- | --- |
| Modules/composition | `verilator-directed[-all]` | Results, ordering, backpressure, faults and recovery |
| XSim | `xsim`, `xsim-lsu-sq-random` | Alternative simulator for the shared directed benches |
| FPU arithmetic | `unit-fpu` | Host/SoftFloat references, rounding, streams and cancellation |
| VPU | `make -C verification/vpu test` | Integer/FP, memory, context and optional Spike comparison |
| Integrated V | `make -C verification/subsystem vector-system-smoke` | MMU, interrupts, restart and device faults |
| Core programs | `rva2{2,3}s64-directed`, `sigtest` | CSR, H/MMU, PMP/PMA, atomics and FP |
| Core differential fuzzing | `fuzz`, `riscv-dv`, `cascade-fuzz` | Generated programs with independent references |
| L2 coherence fuzzing | `make -C verification/l2_fuzz` | Multi-agent randomized L1/L2 coherence, victim release, and refill races |
| Architecture compliance | `riscof`, `riscof-classic` | ACT4/Sail self-checking ELFs and classic RISCOF signatures |
| Formal | `formal`, `formal-scope`, `formal-signoff` | Core, debug, and L2 (`l2_top`, MSHR, directory, data/buffers) proofs |
| UVM | `uvm`, `uvm-chip-regress` | Module scoreboards and whole-chip AXI, interrupts, debug and faults |
| Debug | `jtag-selftest` | DTM/DM compliance and OpenOCD smoke checks |
| NEMU | `nemu-{unit,isa,multihart}-check` | Reference ISA, VM, devices and replay |
| Trace replay | `make -C verification/subsystem all` | Frontend, backend and memory composition replay |
| Sampling | `make -C verification/performance help` | Capture, reference validation and workload windows |
| Coverage | `coverage` | Instrumented line/toggle collection; no project-wide percentage gate |

The core's private L1 memory connects through `l2_client_if` to the cluster's
`rapt_l2_subsystem` and router. A core or memory-only check stops at that client
port; whole-chip checks include the shared subsystem. Preserve this scope when
interpreting results. A compile, local proof or synthesis run does not establish
whole-core correctness or board timing closure.

## Directed checks

```sh
make -C verification verilator-ioq-store-stage-rv32 verilator-ioq-store-stage-rv64
make -C verification verilator-fetch-prediction-rv32 verilator-fetch-prediction-rv64
make -C verification verilator-l1d-writeback-rv32 verilator-l1d-writeback-rv64
make -C verification verilator-l2-forwarded-client-rv32 verilator-l2-forwarded-client-rv64
make -C verification XSIM_RAPT_CONFIG=formal \
  verilator-l1i-reset-dominance-rv32 verilator-l1i-reset-dominance-rv64
make -C verification w4-scaling
python3 verification/scripts/directed_registry.py list
```

`verilator-directed` is the selected gate; `verilator-directed-all` includes every
registered directed check. The registry rejects missing targets and orphaned
configuration overrides. `XSIM_RAPT_CONFIG` selects a preset (`default` by default),
while target suffixes select RV32/RV64. Some tests explicitly select a preset or
parameter matrix; inspect their row in `directed-tests.mk` before overriding it.
`VERILATOR_DIRECTED_DELAY` and `VERILATOR_DIRECTED_SEED` control tests that expose
random bus timing. Shared flags are in `VERILATOR_DIRECTED_FLAGS`.
The L1I reset check reaches a stalled refill through ordinary requests, then checks
cold and warm reset, pending invalidation, pipeline recovery and request reissue.
The supported `xsim-*` aliases select the same rows in `directed-tests.mk`;
there is no separate XSim source/define table. They forward shared delay/seed
settings and translate plusargs for XSim. `LSU_SQ_RANDOM_SEED` still supplies the
legacy SQ seed unless `VERILATOR_DIRECTED_SEED` is explicitly set.
XSim/UVM runners require their completion marker and reject tool/UVM errors even
when the simulator process returns zero.

### L2 prefetch and refill capacity

```sh
make -C verification verilator-l2-prefetcher-rv32 verilator-l2-prefetcher-rv64 \
  verilator-l2-prefetcher-wide-rv64 verilator-l2-mshr-ids-rv32 \
  verilator-l2-mshr-ids-five-rv64 verilator-l2-mshr-ids-rv64
```

The stream tests cover physical page crossings, degree changes, allocation
credit and stalls. The ID tests fill the normal MSHRs, queue a secondary on
the last slot, return lines in reverse order and check a direct read on ID 8.

The following checks cover all three memory widths and both inclusion policies.
Run them in Bash from the repository root after `source env.sh`.

```bash
make -j4 -C verification verilator-l2-{mem-width,mshr-ids}-{rv32,rv64,bus64} \
  verilator-l2-write-coalesce{,-inclusive}-{rv32,rv64,bus64} \
  verilator-l2-prefetcher-bus64
make -C verification/l2_fuzz combined JOBS=4
```

The combined fuzz target alternates four read streams and conflicting writes
for one million cycles. It requires eight occupied MSHRs at peak, prefetch
allocation, merged scalar writes and full-line Puts. The coalescing test also
drives a 128-beat INCR burst through FIFO wraparound and backpressure.

For the [write-stream workloads](../docs/perf-iterations.md#l2-full-line-write-coalescing)
build with `-DRAPT_AXI_OBSERVE`. Capture stdout and stderr in each log. Run
`python3 verification/performance/l2_write_stream.py --width 128 SET.log COPY.log ZERO.log`
on the three timed images. Use width 64 for the RV64 override or 32 for RV32.
The checker pairs accepted AW and W transfers in order, checks every destination
byte and counts outer AR and R traffic separately. With L2 enabled it uses
`L2_OBS` for the inner writes. To reproduce the baseline L2 comparison, apply
the same observation block to the baseline simulator and pass `--width 64 --expect-rfo`.
The separate `-DVERIFY` images deliberately read the destination after cache maintenance.

Build the two RV64 framebuffer images from the repository root.

```sh
mkdir -p verification/build
for mode in linear four; do
  out=verification/build/l2_framebuffer_$mode
  flags=
  if [ "$mode" = four ]; then flags=-DFOUR_STREAMS; fi
  riscv64-elf-gcc -march=rv64im_zicsr -mabi=lp64 -nostdlib -nostartfiles \
    -static -Wl,-Ttext=0x80000000 -Wl,--no-relax -Wl,-e,_start $flags \
    verification/xsim/l2_framebuffer.S -o "$out.elf"
  riscv64-elf-objcopy -O binary "$out.elf" "$out.bin"
done
```

Run each image from reset with the RV64 `default-w4-l2` simulator. Use a
separate build profile with `VFLAGS=-DRAPT_L2_NORMAL_MSHRS=5` to compare
five normal slots against the preset's eight. Keep `--mem-read-latency`
the same between builds. Both images checksum 65,536 bytes. The four-stream
image interleaves four 16 KiB spans with a 64-byte gap between spans.
The first two hexadecimal lines give loop cycles and retired instructions.
Divide instructions and bytes by the first count to get IPC and bytes/cycle.

### Netboot DMA and cache maintenance

```sh
make -C verification verilator-netboot-dma-rv32 verilator-netboot-dma-rv64
make -C verification verilator-netboot-dma-rv32 verilator-netboot-dma-rv64 \
  NETBOOT_DMA_PLUSARGS=+FILE_BYTES=25165824
make -C verification verilator-l2-hit-stream-rv32 verilator-l2-hit-stream-rv64
```

The netboot bench drives the memory interfaces used by the firmware's four-slot
RX ring, descriptor MMIO, CBO retirement, byte copies and CRC-table loads. It
connects the Ethernet RX DMA and the full `default-w4-l2` memory subsystem to
a shared byte-addressed DDR model. The default file is 1,114,149 bytes and
spans at least 17 congruent lines per L2 set. The 24 MiB run includes the terminating
empty TFTP data block. Each run checks the received bytes, the unaligned
destination through the CPU, both adjacent bytes and the final contents of DDR.
Instruction execution, MAC/PHY timing and the board DDR controller are outside
this bench.

In non-inclusive mode, the L1D writeback queue keeps a physical line dirty through
its B response. Stores, port-B reads and targeted maintenance consult those line
matches. Refill installation also checks the victim and yields to invalidation.
Before publishing an RX descriptor, the firmware drains dirty ownership for that
slot. After DMA completion the sampled range kills clean speculative MSHRs, and
the retired CBO orders the L2 lookup behind earlier writes and refills. The bench
observes publication with an ordered device read and checks DDR byte by byte.

Two concurrent LSU streams exercise dirty writebacks against resident L2 reads.
The companion hit-stream test stalls a blocking install response, accepts an AW
to another set and collides its W with the next read bank. It checks every beat
against the installed way. It also installs two independent MSHRs during dirty
eviction and checks the nonzero slot's deferred burst across a line boundary.
The depth-one `l2_rw_order.sby` checks grants over
symbolic state, including CBO admission, read bypass of AW and selection of a
late MSHR response. The writeback-MSHR test holds B responses and checks the
second load port with an independent resident line, a queued line and an
arriving store. It also checks the walker's value after a merging store sets a
resident PTE's valid bit and after a dirty PTE leaves L1D for memory.

The netboot runs assume successful DDR responses. An outer write error during
L2 CBO writeback enters the documented sticky `C_ERROR` state and requires reset.

The RV64 whole-SoC test `verilator-fpga-soc-scene-w4-l2` executes Sv39 and RVV
code while the board DMA shares the DDR port. Its user-mode `vmor.mm` exposed a
lost issue when the FPGA queue selected a vector before the VPU could accept
it. `iq_vector_head.sby` checks the ROB head and VPU readiness at the banked
queue output. The paired `verilator-iq-vector-head-lutram-rv32` and
`verilator-iq-vector-head-lutram-rv64` tests check release and scalar bypass.

RTL files resolve by module name, with `rapt_pkg.sv` first and other RTL files as
Verilator libraries. Testbench tops resolve from their actual `module`
declarations, including multiple scenarios in one source file. Neither requires
a filename exception table when RTL or benches are split or renamed. Duplicate
top names fail source discovery.

Add paired checks with `XLEN_TEST(name, top, helpers, flags, plusargs, follow-up)`
in `directed-tests.mk`. `DIRECTED_TEST` handles explicit target lists and parameter
matrices. Only name non-RTL helper sources. Escape recipe-time Make variables as
`$$`. Keep unusual multi-command recipes explicit.

Prefer scenarios in an existing family and shared fixtures in `xsim/`. Check
observable results, accepted transactions, ordering, exceptions and recovery.
Avoid checking private state names, array layout, a particular pipeline stage or
exact cycle counts unless they are part of a documented interface contract.
Storage replication, local arbitration and one-off pipeline experiments do not
need permanent standalone regressions when composition checks cover the outcome.
Use waveforms and a minimal payload when a behavioral failure needs diagnosis.

## Architectural programs and fuzzing

```sh
make -C verification/subsystem rva23u64-smoke CONFIG=default
make -C verification/subsystem rva23u64-linux-probe
make -C verification/subsystem rva23s64-linux-probe
make -C verification/subsystem vector-profile-smoke XLEN=32 CONFIG=default
make -C verification/vpu top TOP_SUITE=zvkt XLEN=64
make -C verification rva22s64-directed RVA22S64_XLEN=32
make -C verification rva22s64-directed RVA22S64_XLEN=64
make -C verification rva23s64-directed
make verify-sigtest
make verify-fuzz
make verify-coverage
```

The RVA23U64 smoke target uses the default hardware profile and runs Zvbb,
Zvfhmin, Zfa, Zawrs, and pointer masking through the AXI core. The memory
cases cover misaligned vector elements, noncontiguous page mappings, restart,
fault-only-first behavior and side-effect device isolation. The Zvkt target
compares latency across different data operands with the execution controls held fixed.
The Linux probe targets build `rva23-check` (user-only) and `rva23s64-check`
(including KVM hypervisor probe) in `BUILD_DIR`. Place either in the netboot
initramfs and pass `rdinit=/rva23-check` or `rdinit=/rva23s64-check`.
`rva23s64-directed` runs Svnapot, Sscofpmf, Smstateen/Ssstateen, Smnpm/Ssnpm,
two-stage Sv39 x Sv39x4 translation, HLV/HLVX/HSV, Sstc, and guest V regressions
against the NEMU reference across delayed AXI beats.

The RVA22S64 case table is in `verification/Makefile`; RV64-only cases are skipped
in RV32. Each guest has a separate output directory. Override `RVA22S64_NPC` and
matching `NEMU_SO_32` / `NEMU_SO_64` for externally built simulators/references.
The MROM follows the guest's XLEN independently of `ISA`. Script runners compile
with the shared platform include path; addresses come from
`app/lib/raptor_platform.h`.

Use `ISA=rv32|rv64`, `SEED`, `FUZZ_NUM`, `FUZZ_LEN`, `TIMEOUT`,
`MEM_RANDOM_DELAY` and `MEM_RANDOM_SEED` to make fuzz runs reproducible. Record
preset, XLEN, source fingerprint, seed, command and result together. Inspect the
retained failing program and log before broadening a campaign.

ACT4 uses Sail-generated expectations and self-checking ELFs:

```sh
make -C verification riscof-setup
make -C verification riscof-gen ISA=rv32
make -C verification riscof-run ISA=rv32
make -C verification riscof-gen ISA=rv64
make -C verification riscof-run ISA=rv64
```

`ACT4_CONFIG`, `ACT4_EXTENSIONS`, `ACT4_ELF_DIR` and `ACT4_TIMEOUT` select the
configuration, corpus, output and run budget. Generation success alone does not
prove that tests were selected or executed. See the
[RV64 supervisor configuration](riscof/raptor-rv64s/README.md) for Sv39/Svade and
Zfhmin/D selection. Historical acceptance ledgers are not evidence for current
RTL; retain actual reports with each source/configuration snapshot.

Classic RISCOF remains available through `riscof-classic` and
`riscof-classic-nemu`; it uses its pinned Sail/reference setup independently of
ACT4. `scripts/test_riscof_classic_runner.py` and
`scripts/test_riscof_classic_sail.py` check failure handling without an EDA run.

## External generators and model checking

```sh
make -C verification riscv-tests-setup RISCV_TESTS_ROOT=/tmp/raptor-riscv-tests
make -C verification riscv-tests ISA=rv32 RISCV_TESTS_ROOT=/tmp/raptor-riscv-tests
make -C verification riscv-dv ISA=rv64
make -C verification formal-pono-recovery PONO_OUT=/tmp/raptor-pono
make -C verification cascade-setup CASCADE_ROOT=/tmp/raptor-cascade
make -C verification cascade-fuzz ISA=rv64 CASCADE_ROOT=/tmp/raptor-cascade
```

Pins and options live in `external-verification.mk`. Setup rejects wrong or dirty
upstream revisions. RISCV-DV needs its supported Python environment; its M-mode
projection does not establish complete supervisor, interrupt or ISA coverage.
Cascade needs Spike, the matching NEMU reference and Python 3.11+. Failures and
seeds are retained; timeouts or missing observations must not count as passes.
Pono needs native Slang/Yosys, Pono and btorsim; distinguish bounded runs from
inductive proofs. `extended-campaign` combines isolated lanes and records their
source snapshots and individual budgets.

## Formal, UVM and reference checks

`make -C verification/formal help` lists block formal entry points.
ALU and CLINT checks use their native matrix drivers through these Make targets.
`formal-scope` inventories evidence; `formal-signoff` requires the configured
receipts/reviews. Native elaboration and individual proofs do not qualify
unrelated RTL or prove system-level progress. Keep assumptions, depth, tool
versions, activation witnesses and counterexamples with the result.

`script-unittests` covers shared runner and evidence checks without EDA tools.
Native driver regressions (`python3 verification/scripts/test_formal_drivers.py`)
also need Slang support for `$past` and initialization. Select the compatible
Yosys executable with `RAPTOR_YOSYS_REAL`.

With assertions enabled, `RAPT_FORMAL_NATIVE` lowers clocked implications for
native Slang. Next-cycle checks cancel pending obligations on asynchronous reset;
sampled expressions keep their clock context. Array reads may need named
assertion-only predicates. Enabling this frontend mode is not proof that the
embedded contracts hold; retain their counterexamples and producer obligations.
Formal scope and native matrix drivers honor fixed-XLEN preset declarations.

`formal-clint` qualifies the production bus interface, register byte lanes and
timer/interrupt state. Its default divider bindings are 1, 3, 5, 10, 20, 25, 50 and
100, including FPGA clocks and documented clock/timebase examples. The
Python driver's `clint --dividers` option selects an explicit set; other divider
overrides need additional bindings. `FORMAL_CLINT_PRESETS` limits focused work.

The native CLINT and AXI drivers accept `--reuse-evidence` for a completed matrix
from the same Yosys build. Every requested binding is freshly elaborated. Reuse
requires identical complete frontend graphs, audited induction commands and logs,
and every activation query and witness. Mutation controls run again. The Make
variables are `FORMAL_CLINT_REUSE_EVIDENCE` and `FORMAL_AXI_R_BUFFER_REUSE_EVIDENCE`.

`make -C verification formal-sram FORMAL_SRAM_ARGS=--qualify` also emits SRAM
binding reviews and receipts. It compares each requested preset and synthesis
context with the complete proved memory graph. Add `--presets formal` inside
`FORMAL_SRAM_ARGS` for focused binding work; other profiles remain pending.
The `smtbmc-induction` receipt method checks the fixed native preparation recipe,
actual base and induction passes, complete predicate inventories and every cover
waveform. Macro cases use registered functional port models; physical macros and
timing are outside this RTL equivalence claim.
The SRAM observer samples its initial word without constraining DUT storage,
then checks all bits through partial writes and reads of unwritten data.

`python3 verification/scripts/formal_contract.py completion-guard --output <directory>`
qualifies complete completion-owner guards with unconstrained inputs. The matrix
checks live generation identity, executing state, both payload policies and unused
index encodings against an independent owner-table walk. It includes singleton,
odd and power-of-two table sizes, over-wide indexes, all base profiles and both
synthesis contexts. Five mutations must produce actual counterexamples. Other
parameter overrides and producer/ROB lifetime contracts remain separate work.

`make -C verification formal-debug` runs the common debug contract driver.
Its default `formal` preset exercises RV32/RV64, DM physical addresses of 32 bits
and RV64 38 bits, and arbiter read/write credit pairs (1,1), (2,2), (32,1), (32,4).
Use `FORMAL_DEBUG_ARGS="--blocks dm arbiter --presets formal"` for focused work.
Positive cases require base and induction passes plus a waveform for every cover;
each injected RTL fault must fail an assertion and produce a counterexample.
`--controls skip` is exploratory and records that policy in the result.

The DM checks include precise halt capture, held resume, SBA stalls, malformed
responses, bus errors, byte strobes, busy access, autoincrement and deactivation
while a transfer drains. Its responder needs no fairness assumption. Arbiter
proofs assume legal stalled AXI sources, reserved SBA ID 7, bounded core credits
and responses following accepted addresses; they check ownership, response
routing, backpressure and idle accounting. These producer obligations still need
composition with the actual core, SBA and router.

SymbiYosys L2 and SMP formal specifications under `verification/formal/`
(`l2_top`, `l2_mshr_frontend`, `l2_refill_mshrs`, `l2_directory`,
`l2_data_array`, `l2_buffers`, `l2_ctrls`, `coherence_hub`, `l1d_smp_probe`,
`clint_smp`, and `plic_smp`) check MSHR uniqueness, directory/1RW SRAM hazard
freedom, non-inclusive victim release ordering, refill data integrity, cross-hart
snoop probe/dirty-intervention serialization, and multi-hart interrupt routing,
paired with the randomized multi-agent Verilator L2 coherence fuzzer in
`verification/l2_fuzz/` and 2-hart/4-hart cluster coherence/atomics stress benches
(`tb_rapt_smp_smoke`, `tb_rapt_smp_coherence_atomics`, `tb_rapt_smp4_stress`).

The step check reuses the complete production ROU wrapper and checks admission
capture, single-lane entry, token preservation, fetch blocking, interrupt masking
and delayed resume acknowledgement. Its four-edge base case and induction prove
unbounded safety; this does not establish instruction execution or retirement.
The reset check composes the production arbiter with a verbatim copy of the
inline controller from `rtl/rapt.sv`, retaining its source offsets and hash.
Upstream core/L2 quiescence, top-level wiring, other parameter domains and system
progress remain open. These debug results emit no whole-unit signoff receipts.

The [UVM guide](uvm/README.md) covers module environments and the independent
whole-chip scoreboard. Whole-chip runs require a class-capable Verilator and
Accellera sources selected with `UVM_HOME`. The IQ/CSR interface, package and top
are kept together in one source per module family; top names and public targets
are unchanged. XSim's historical larger-class elaboration limitation is separate
from a DUT failure.

NEMU checks use `nemu/check.py NAME`; `NAME --help` lists per-check options.
`nemu/nemu.mk` defines targets, while `nemu/lib`, `nemu/isa`, `nemu/multihart` and
`nemu/tests` hold shared adapters and suites. Vector unit comparisons share
`nemu/tb_vector_units.sv`, with a separate top for each operator and the existing
`vector-<unit>-rtl` commands. The
[NEMU guide](../nemu/README.md#checks) documents model capabilities and VM/replay
limits. These reference-only features are distinct from current RTL support.

## Regression and maintenance

```sh
make regression-plan
make regression REGRESSION_XLENS="32 64"
make regression-test
make -C verification make-targets-test sta-flow-check sta-entrypoints-test
make format FORMAT_SCOPE=all
make format-check FORMAT_SCOPE=all
```

The runner formats first and prepares shared decoders, CoreMark dependencies
and SRAM libraries once. Each NEMU and NPC CoreMark check uses its own build
configuration. RV32 and RV64 STA can overlap one another and the FPGA build.
The FPGA timing check starts after the bitstream build succeeds.

`REGRESSION_JOBS` caps concurrent checks. By default the runner divides the
available CPU count by `REGRESSION_TOOL_JOBS`, with a minimum of one check.
The tool budget controls the parallelism inside each build. The plan lists
each command and its prerequisites. Use `REGRESSION_SUITES`, `REGRESSION_BOARD`,
`REGRESSION_TIMEOUT`, `REGRESSION_ITERATIONS` and `REGRESSION_OUTPUT` to select a run.

Application benchmarks and their comparison limits are documented in
[app/README.md](../app/README.md). Physical timing/area checks belong in `synth/`
and `layout/`; run small blocks before composition blocks and reserve full STA
or FPGA implementation for candidates that pass those checks.

For comparisons between prebuilt simulators, use `scripts/width_evaluate.py`
with repeated `--profile LABEL=BINARY` arguments, or
`scripts/execution_port_workloads.py` with profiles and `--workload LABEL=IMAGE`.
Their `--help` output lists input/reference and output options;
`scripts/execution_port_report.py` summarizes the latter's results. Keep the
compared images and memory settings identical. Fixed port/scan-width experiment
targets and PRF/RNU snapshot proofs have been retired; current contract checks,
formal entry points and generic synthesis flows remain available.

## Direct chip Flash

The [direct Flash integration](../docs/chip-flash.md) has paired RV32/RV64
`verilator-spi-flash-*`, `verilator-spi-flash-delayed-*`,
`verilator-spi-flash-identity-*`, `verilator-spi-flash-max-time-*` and
`verilator-spi-flash-boot-*` checks. The
CPU checks build raw firmware using `CROSS_COMPILE` and execute reset-vector XIP,
RAM initialization/execution and Flash erase/program/readback without the custom
FPGA bridge. Set `BUILD_DIR` outside the checkout for images, binaries and logs.

`verilator-chip-xspi-boot-rv32` / `-rv64` execute default ROM-XIP, JTAG/SBA
selection of the bridge, repeated ndmreset, return to Flash with retained octal
protocol, and chip-reset default restoration. They check IRQ in both modes and
released pad ownership during switching. `verilator-chip-io25-rv32` / `-rv64`
exercise two pad-level ROM-XIP boots, reset, JTAG IDCODE, both UARTs, GPIO and a
verified EBREAK good trap. Outputs belong in an external `BUILD_DIR`.
