---
title: Microarchitecture
---

# Microarchitecture

The default core is two-wide with a 32-entry ROB. Start with the
[configuration table](#default-configuration), then follow the pipeline and block
contracts below. Capacities refer to the current RTL; cycle sequences describe
scalar instruction paths. The default RV32/RV64 pipeline includes
[V 1.0](./vpu.md). See the [ISA and profile matrix](./README.md#isa-scope) for
the selected extensions and RV64 user/supervisor profiles.

## Pipeline stages

`En` is the n-th clock edge that captures an instruction; cycle *n* is the logic between `En` and `En+1`. An ALU instruction passes 13 edges from fetch PC to retirement: 9 in-order edges up to ROB allocation, 1 to enter an issue queue, 1 to execute, and 2 to write back and retire. Every ordered buffer is registered without empty-queue fall-through, so each one costs an edge even when it is empty.

The numbers assume warm L1I/L1D, ready operands, free queue capacity, and no redirect. They were confirmed by tracing single instructions through the integrated core (default preset, RV32, isolated by serializing CSR writes). In all standard presets where `RenameWidth == DispatchWidth`, `rapt_backend` enables `DirectDispatch=1`, which dispatches an in-order prefix directly from UOQ/ROB and bypasses `rapt_rob_dispatch_window`, `rapt_operand_value_spill`, and `RegisteredDispatchPayload`. `RAPT_FETCH_RESPONSE_STAGE` and `RAPT_IOQ_LOAD_RESPONSE_STAGE` are 0 in all `default*` presets.

| Edge | Register (module) | Logic in the preceding cycle | Kind |
| --- | --- | --- | --- |
| E0 | Fetch PC `pc_ifu_q` (IFU) | Next-PC select: BPU prediction, IDU resteer, recovery or flush redirect, L1I data pre-read | loop |
| E1 | Fetch packet `held` (IFU) | L1I tag compare and way select, instruction walk and RVC handling, packet cut at a control instruction | logic |
| E2 | FQU | Queue write | buffer |
| E3 | IDU input | Queue read and regrouping | buffer |
| E4 | RNQ (RNU) | Decode; decode-time jump, return and target correction; speculative history update | logic |
| E5 | `rename_pipe` (RNU) | Rename: map lookup, intra-group dependencies, free-list and checkpoint allocation | logic |
| E6 | `rapt_operand_stage` | None (pipeline register) | buffer |
| E7 | UOQ (ROU) | UOQ admission of tags and constants | buffer |
| E8 | ROB entry / direct prefix dispatch (ROU/DPU) | ROB allocation; when `DirectDispatch=1`, in-order prefix dispatch reads PRF with completion bypass and steers to issue queues | logic |
| E9 | Issue-queue entry, or IOQ load request | Issue-queue admission (or dispatch window when `RenameWidth != DispatchWidth`) | logic |
| E10 | Completion register | Issue select, execute, completion guard, local wakeup | loop |
| E11 | `ROB_WB` (ROU) | ROB writeback, registered wakeup, recovery transaction | logic |
| E12 | Commit (ROU/CMU) | In-order retirement, RAT and free-list update, CMU broadcast | logic |

"Kind" marks where to look first when you re-split the pipeline. *Buffer* cycles hold little more than a queue write or read. *Loop* cycles are single-cycle feedback loops: E0 feeds the fetch PC back to itself, and E10 lets a dependent issue on the next cycle. Splitting a loop cycle costs IPC directly; splitting a logic cycle adds an edge to every instruction.

Per-class edge sequences:

```text
ALU     E0..E8 | E9 ALQ entry  | E10 completion | E11 ROB_WB | E12 commit                    13 edges
Load    E0..E8 | E9 request    | E10 L1D data   | E11 completion | E12 ROB_WB | E13 commit   14 edges
Store   E0..E8 | E9 IOQ entry  | E10 addr/perm  | E11 completion + SQ | E12 ROB_WB | E13 commit, then SQ drain
MUL     E0..E8 | E9 MDQ entry  | E10 M1 | E11 M2 | E12 completion | E13 ROB_WB | E14 commit     15 edges
Branch  E0..E8 | E9 BRQ entry  | E10 completion | E11 recovery register | E12 = target E0 on a mispredict
```

The load row is an aligned, cacheable Bare-mode hit whose base register is ready at dispatch, so the load enters the registered request stage directly from dispatch. The store row completes when its address and permission are checked; it drains from the SQ after commit. Divides use a quotient-span normalized radix-8 (3 bits/cycle) restoring divider with 1-cycle early-outs (`b == 0`, `|b| == 1`, `|a| < |b|`) and `ceil((clz(|b|) - clz(|a|) + 1) / 3)` iterations. FP units add their own latency, with the shared FMA/MUL product pipeline at four stages (`FmaLatency=4`, five-cycle latency through completion).

| Dependency or event | Cycles |
| --- | --- |
| ALU -> dependent ALU or branch | 1 (back to back) |
| Load hit -> dependent ALU | 2 |
| MUL -> dependent ALU | 3 |
| Result -> a consumer outside ALQ/BRQ (ROU dispatch bypass, IOQ, MDQ, FEU integer sources) | +1 over the rows above |
| Branch mispredict, from branch execute to target execute | 12 |
| Unpredicted direct jump, corrected in IDU | 3 bubbles before the target reaches IDU |

The first three rows rely on local wakeup: ALQ and BRQ take integer, load, branch-link and MUL results straight from the accepted completion before it is registered. FPQ does the same for FP results. Every other consumer sees only the registered completion, so it waits one more cycle.

The mispredict row assumes the branch is at the ROB head. Its recovery transaction is registered
at E11. IFU captures the target at E12 and pre-reads L1I. A checkpointed branch can restart
rename after fast rewind while older work is still in the ROB. A branch that uses the precise
retirement flush keeps target instructions in FQU until that flush.

These are ideal sequences, not fixed latencies. Queue or operand waits, `ROB_DP` residence, translation, cache misses, MSHR replay, and bus responses all lengthen a path. Retirement needs the stored `ROB_WB` state and an owner inside the ready head prefix. Reset or flush kills a completion before it is registered.

The `default*`, `small-cache`, and `middle-cache` presets use L1D write-back:
- Eligible cacheable store hits complete locally. Without inclusive L2, aligned full-word
  misses can also allocate locally. With L1D MSHRs and a non-inclusive client, other store misses
  complete when an MSHR accepts their bytes.
- Device, uncacheable, and other nonallocating stores wait for the B response.
- Explicit write-through configurations without L2 can set `RAPT_POSTED_WRITES=4`. Eligible stores are then released when AXI accepts the write, with up to four B responses pending.

## Organization

Raptor is a configurable RV32/RV64 out-of-order core with a two-wide default
preset. `rapt_core` composes `rapt_frontend` (prediction, fetch, FQU, decode),
`rapt_backend` (rename, operand stage, ROB, dispatch, issue, completion, LSU,
precise commit), and `rapt_memory` (L1I, L1D, translation, bus interface unit).
The cluster top `rapt` places `rapt_l2_subsystem` between the core and device
router. Every core memory/device access leaves through `l2_client_if`; the
L2 subsystem always owns AXI and the outstanding-transaction budgets, with
cache storage only when enabled by a preset. `rapt_pkg::L2LinkConfig` adapts
the L2 macros into typed capabilities passed to the core, L1s, bus and router. `rapt` supports configurable `NHARTS >= 1`:
single-hart presets (`NHARTS == 1`) retain a zero-overhead bypass, while
multi-hart presets (`*-smp2`, `middle-smp4`, `NHARTS >= 2`) insert
`rapt_coherence_hub` to serialize cross-hart L1D snoop probes, dirty write-back
interventions, Zicbom CMO broadcasts, and LR/SC invalidations, and force L2 to
non-inclusive mode (`Inclusive = 0`). The single-hart `default-l2` and
`default-w4-l2` presets also select this policy. A clean L2 victim can be
discarded and a dirty victim writes back to outer AXI. L1D can retain a newer
copy until coherence or software cache maintenance requests its publication.

`rtl/` holds only the processor. Its directories follow the instance hierarchy
under the cluster top `rapt`:

```text
rapt (cluster)                 rtl/rapt.sv
|- rapt_core [0..NHARTS-1]     rtl/core/
|  |- rapt_frontend            core/frontend/       BPU (branch_predictor/), IFU, FQU, IDU
|  |- rapt_backend             core/backend/        rename/, rob/, dispatch/, issue/,
|  |                                                regfile/, commit/ (CMU, CSR),
|  |                                                ieu/, feu/, fpu/, vpu/, lsu/
|  `- rapt_memory              core/memory/         icache/, dcache/, mmu/, replacement/,
|                                                   bus unit; PMP in core/pmp/
|- rapt_coherence_hub          rtl/uncore/          cross-hart snoop coherence (NHARTS >= 2)
|- rapt_l2_subsystem           rtl/uncore/          AXI master, budgets, l2cache/ if enabled
|- rapt_router                 rtl/uncore/
|- CLINT, PLIC, DW WDT         rtl/uncore/irq/
`- DM, DTM, debug arbiter      rtl/uncore/debug/
```

`rtl/common/` and `rtl/sram/` hold shared leaves such as queues, selectors and
SRAM wrappers. Interfaces, macros and types are in `rtl/include/`, presets in
`rtl/configs/`, and generated decoders in `rtl/generated/`.
With `RAPT_V_EXTENSION`, `rapt_backend` instantiates `rapt_vpu_core` from
`core/backend/vpu/`. `make -C verification rtl-structure-check` enforces the
core/uncore dependency boundary.

Integrations that wrap the cluster live with their consumers: `sim/rtl/` holds
the simulation SoC tops, adapters and DPI module; `fpga/` holds the board tops;
`synth/configs/pin-limited/rtl/` holds one tape-out integration with its
pin-limited top, pads and octal link master, also used for Arty validation
([chip top](./chip.md)). Future tape-out integrations belong beside this
configuration in `synth/configs/`.

Registers inside the blocks define the stage boundaries. Default decode,
rename, dispatch and commit widths are each two; instruction queues hold
individual instructions rather than fixed pairs. The `core` and `memory`
synthesis scopes exclude the L2 subsystem. Historical PPA from before this
split requires a matching-boundary comparison.

The [pipeline explorer](./explore.md) is an illustrative cycle model. It does not model current branch recovery, MSHR replay, or the direct integer completion path, so its cycle counts are not RTL timing or CoreMark IPC.

## Frontend: Fetch, queue, and decode

- **IFU and L1I:** The IFU walks complete 16/32-bit instructions in a six-halfword (three-word) L1I lookahead window, keeps any unconsumed suffix in a register, and ends a fetch group at a taken control, serializing, or faulting instruction, or before a second control instruction. A non-first `jalr` starts a new group so the BTB can be queried at its PC. `default-w3`, `default-w4*`, and `default-w8` widen the window to eight halfwords (`RAPT_FETCH_WIDE`); all presets allow a group to continue past a predicted-not-taken conditional branch until the next control instruction, within the available fetch width. L1I is a 16 KiB, four-way cache with 64-byte lines, stored as four independently addressed 128-bit synchronous SRAM banks per way; pre-reads can hide the SRAM cycle for sequential fetch and for line crossings, alongside hit-under-prefetch and an 8-entry pure-DFF FDIP target prefetcher. A miss refills a 32-byte sector (`RAPT_L1I_REFILL_WORDS=8`) with individual AXI reads. The optional IFU response register is disabled in both the generic default preset and the fixed RV64 netboot profile. Miss refills, translation faults, and accepted-request ownership remain in L1I.
- **FQU and IDU:** FQU is a four-entry registered stream queue without empty-queue fall-through; it can regroup instructions across fetch packets. IDU registers its input, decodes each slot combinationally, and corrects accepted direct jumps, return predictions, or stale targets before rename. Flush and recovery invalidate resident frontend instructions.
- **BPU:** The default direction predictor is TAGE (a 1024-entry bimodal base plus three 1024-entry tagged tables with 5/18/64-bit histories across `default*`, `large`, and `chip64-rva23`; the shared small fallback is 256 + 3 x 128), with selectable gshare, bimodal, or static alternatives. Each preset must define exactly one `RAPT_BPU_DIRP_*` selector; if build flags introduce multiple selectors, RTL precedence is TAGE > GSHARE > BIMODAL > STATIC. Defining none causes a preprocessing error; static prediction requires an explicit selector. With lookahead, a packet's first non-first conditional branch uses TAGE's auxiliary read port whenever TAGE is selected; non-TAGE predictors supply not-taken for that query. This is shared behavior, not a separate preset switch. A 512-entry, four-way BTB supplies targets for the packet's first PC, supplemented by a 32-entry context-indexed Indirect Target Table (ITT) for multi-target `jalr` prediction and a 32-entry checkpointed loop predictor (trip >= 32) using exact IFU `history_pc` tracking; the IFU hint table, BTB targets, and ITT are backed by portable `rapt_sram_1r1w` SRAM macros, and IDU resteers and commit-time mispredictions train them. Prediction queries alone do not advance history: accepted conditional instructions update it speculatively at fetch and decode. A misprediction announcement restores GHR/PHR from its rename checkpoint, and a full flush restores the committed history. The RAS (8 entries in `default`, `default-w4`, and `default-w4-l2`; 16 in `default-l2`, `default-w3`, `default-w8`, `large`, and `chip64-rva23`) is updated at decode and restored from a committed copy on flush. TAGE trains directly from live table rows at retirement.

The predictor query PC is `ifu_bpu.nextpc`. IFU and IDU report accepted branch-history events through `history_valid`, `history_taken`, and `history_pc_bit`; IDU also supplies `history_recover` for decode corrections.

## Backend: Rename, dispatch, and execution

- **RNU and PRF.** The eight-entry RNQ feeds integer rename. RNU maps GPRs into 64 physical
  registers, resolves dependencies within each rename group, and eliminates pure constant-zero
  integer operations by mapping them directly to hardwired-zero `p0`. A registered `rename_pipe`
  holds up to `2 x RenameWidth` instructions, followed by a one-group operand stage and the
  ROU's eight-entry UOQ. The UOQ carries physical tags and immediate-derived constants.
  Dispatch reads the PRF and bypasses same-cycle completions. Retirement updates the committed
  RAT and frees replaced mappings. Each of the 12 default branch checkpoints records predictor
  history, RAS state, the integer map and its free bitmap. Older retirements update the saved
  free bitmaps. The same checkpoint ID selects the corresponding FP rename cursor.
- **ROU and DPU:** UOQ feeds a 32-entry ROB (`64` in `default-w3`/`default-w4`) with states `ROB_DP -> ROB_EX -> ROB_WB -> ROB_CM`. When `RenameWidth == DispatchWidth` (all standard presets), `rapt_backend` enables `DirectDispatch=1`, which dispatches an in-order prefix directly into eligible issue queues, bypassing `rapt_rob_dispatch_window`, `rapt_operand_value_spill`, and `RegisteredDispatchPayload`. When `RenameWidth != DispatchWidth`, `rapt_rob_dispatch_window` and the operand spill bank remain available for out-of-order domain steering across blocked domains.
- **Issue queues:** The default ALQ has eight entries and two integer issue ports (`default-w4` and `default-w4-l2` widen to `ALQ=16`, `BRQ=12`, and three integer issue ports while keeping `IOQ=8` and `SQ=8`); BRQ has eight entries, MDQ has four, FPQ has eight, and IOQ has eight. Integer/branch/FP issue queues capture operands and wake on accepted completions; ALQ selection and the simple ALU execute in the same cycle. Current IQ instances use the default `ReclaimOnIssue=0` module parameter in every preset: a slot issued on an edge cannot be reused on that same edge. This delays reuse without adding an execution stage.
- **Execution and completion:** One integer port owns CSR/system operations while multi-port integer ALU pipes also execute Zbb `clz`/`ctz`/`cpop`; FP has an independent completion endpoint. Branches use a separate compare path, and MUL/DIV uses a private queue with a two-stage pipelined multiply and a quotient-span normalized radix-8 (3 bits/cycle) restoring divider (`ceil((clz(|b|) - clz(|a|) + 1) / 3)` iterations plus one normalization cycle with early-outs for `b == 0`, `|b| == 1`, and `|a| < |b|`). For `N` integer ports the guarded fabric has `N+4` outputs: `N` integer, branch, memory, integer MUL/DIV and FP. Every accepted completion enters a completion register.
- **Local wakeup:** ALQ and BRQ capture integer, load, branch-link and MUL results from the live accepted packet. FPQ does the same for FP results.
- **Registered wakeup:** every other operand holder, including the ROU dispatch bypass, IOQ, MDQ and FEU integer sources, wakes from the registered copy, one cycle later.
- **Writeback and recovery:** ROU writes back the registered copy on the next edge, and retirement is possible on the edge after that. Recovery also consumes the registered copy. A ROB slot plus a 4-bit allocation generation identifies each live producer before it can affect ROB, register results or wakeup state.
- **Floating point and commit.** The FP issue queue selects the oldest ready instruction whose
  arithmetic unit has capacity. FMA uses a third source. Independent units allow ADD,
  conversion and integer work to proceed during DIV/SQRT. The fixed arithmetic pipelines
  accept one operation per cycle. MUL and FMA share one four-stage compound-prefix-adder
  product pipeline per precision (`FmaLatency=4`, five-cycle latency through completion). Each unit reserves result-queue capacity before launch and holds
  the owner, data and flags through completion backpressure.
  The FP RAT maps all 32 FPRs, including f0, into a 64-entry, 64-bit physical register file.
  Consumers retain their physical source names through issue. A checkpointed branch records
  the FP allocation cursor after its lane. Fast rewind restores that mapping and releases the
  younger names. Retirement updates the committed RAT, frees each replaced mapping and marks
  FS dirty for an FP register write. The LSU captures renamed FP store data at dispatch and
  publishes nonfaulting loads through the completion fabric, including younger loads before
  IOQ-head removal. RV32 FLD uses the A lane's two-beat payload. RV64 FLD can use A or B.
  ROU retires a ready prefix in order and ORs its FP exception flags. CSR/system operations
  serialize FRM/FS changes. An ordinary commit group admits at most one store and one
  control-flow instruction (4-wide ROB presets allow two control-flow instructions per cycle
  with a two-entry deferred TAGE update queue) and may retire younger ordinary instructions after that store.
  CMU broadcasts retirement, redirect, fence and trap effects. CSR holds privilege,
  translation, interrupt and PMP state.

On RV64, `RAPT_BPU_PC_ISOLATION` defaults to 1. The high virtual PC bit
selects the half of the bimodal table and participates directly in TAGE, BTB
and indirect-target tags. This distinguishes low and high virtual addresses
during prediction across user/kernel transitions.

### Vector execution

The integer system port issues the raw vector encoding and resolved scalar operands to the VPU
with speculative `vset` configuration rename (`rapt_vset_rename`). Its adapter retains the ROB
slot and allocation generation, and execution starts with authorization from the matching head.
The VRF uses dual-bank 1R1W simple-dual-port SRAM (`rapt_sram_1r1w`) for overlapped read/write
across row-SIMD integer/fixed-point/slide/gather, FP-stream, and segment-transpose datapaths.
`default-w4`, `default-w4-l2`, `large`, and `chip64-rva23` further enable a four-entry decoupled
vector issue queue (`rapt_vpu_viq`) and 32-register scoreboard (`rapt_vpu_scoreboard`) for
VLSU/VALU chaining (`RAPT_VPU_VIQ_ENTRIES=4`, `RAPT_VPU_CHAINING=1`). Scalar/FPR results,
accrued FP flags and exceptions use the guarded integer system completion port.

Vector memory drains older writes and fills, then takes ownership of the shared
data MMU and L1D interfaces (with a split R/W 4 KiB page cache, two-beat unaligned load
splicing, page-safe store coalescing, and in-row `vlseg2/3/4`/`vsseg2/3/4` transpose).
Translation and PMP/PMA checks apply to each request.
The VPU holds its owner through the final load/store response. Traps retain
`vstart`, so completed elements remain visible and the faulting instruction can
resume. In an RV64 guest, the same data path applies both translation stages
and returns guest page-fault metadata. See the [VPU manual](./vpu.md).

## Memory: LSU, L1D, translation, and bus

- **LSU:** IOQ computes addresses through one per-entry preparation register (with decoupled Load/Store AGU arbitration and an 8-entry store-data cache), checks older-store dependencies (including 6-bit `[11:6]` block disambiguation for `cbo.zero`), and can issue a younger ready load when older stores are resolved and nonconflicting or when predicted independent by the Store-Set Lite memory dependence predictor (`rapt_lsu_store_set`). A load also waits for older unfinished loads of the same bytes, as it could return an older value otherwise. Atomics and uncacheable/MMIO accesses remain ordered at the IOQ head. An aligned full-width store in the unified 8-entry SQ (`16` in `default-l2`, `default-w3`, `default-w8`, `large`, and `chip64-rva23`) may forward to a load contained in the same word; unresolved or stale-context stores block unsafe forwarding. All presets allow contained narrow-load forwarding in Bare mode; partial overlap without full byte coverage still blocks. The IOQ allocates a store's SQ entry when its completion is accepted; ROB commit marks that entry committed; the SQ drains committed entries in order to L1D or the bus. If the next committed store overwrites all bytes of an entry, the SQ skips its write, but at most 1024 times in a row because other harts only see stores that are written. Flush discards speculative SQ entries but preserves committed ones. In every preset, a load whose base arrives on an eligible registered completion (including memory-port results for pointer chasing; MUL/DIV-port results are excluded) can form its address directly in the registered request stage. All presets also sample older-store disjointness and ordering before early completion and precheck the oldest ready eligible resident store's permission.
- **Memory completion contract:** Load, store, and atomic results use one typed IOQ completion packet and one owner check before ROB writeback. A store-side permission fault takes priority over an atomic read fault; a non-faulting completion reports zero exception cause. A same-cycle reset or pipeline flush suppresses the completion and speculative SQ handoff, while already committed SQ entries retain their independent drain lifetime. An early younger-load broadcast is restricted to a clean result and keeps its IOQ entry until ordered removal. The store permission check remains registered; an ordinary L1D hit can use the direct response path when `RAPT_IOQ_LOAD_RESPONSE_STAGE=0`. Setting that macro to `1` captures the response before completion and disables live response wakeup across that boundary. In every preset, the SC reservation decision is registered, and the SQ load path registers PMP decisions when they cannot bypass. The memory endpoint checks the ROB owner contract with a verification assertion rather than a combinational owner lookup. The shared completion register described above is after accepted operand wakeup; there is no separate preset-controlled memory completion register before CDB fanout.
- **Wider configurations:** This contract is lane independent, but the current IOQ still presents one memory completion packet per cycle and the L1D A/B load paths share one data SRAM read port. Raising dispatch and integer issue widths to four, eight, or sixteen does not add memory completion or hot-hit read bandwidth. If a fraction `f` of committed instructions needs this memory completion port, its steady-state IPC ceiling is `min(issue width, 1/f)`, even with perfect frontend and cache hits. A future multi-lane LSU must apply the same owner, exception, flush, and SQ handoff rules to each accepted packet; then it needs explicit completion arbitration, enough cache banks/read ports, and SQ admission bandwidth. With sixteen integer lanes, the current `N+4` completion fabric already has twenty broadcast endpoints, so banked/distributed wakeup and physically local completion paths also need measurement before adopting that width. Widening dispatch alone does not provide those resources.
- **L1D:** The default 16 KiB, four-way L1D has 64-byte lines, banked synchronous SRAM, four physical-line MSHRs (`6` in `default-w4` and `default-w4-l2`; `8` in `default-w4-l2-smp2`), a 16-entry best-offset load prefetcher, separate load/store DTLB lookup replicas, and a shared data PTW. Cacheable replayable loads translate and pass permission checks before allocating a miss. IOQ parks these requests and retries them after a wake; a held miss also yields to a late local store so the store can reach the idle cache port, and normal reads overlap with resident single-bank stores; independent Sv32/Sv39/Sv48 misses can overlap, including later page walks while earlier refills remain outstanding. Same-line misses share a refill, and demanded words can return before RLAST. Replays recheck translation and permissions. MMIO, atomics, and nonreplayable split accesses retain the ordered path. The B hit-under-miss channel (`RAPT_LSU_HUM`) also accepts eligible host translated
  loads on a DTLB hit with readable, uniform, cacheable main-memory permissions. A conflict,
  invalidation or unavailable bank sends the load back to the A path. Larger capacities are available as [optional presets](#optional-l1d-capacities).
- **Store policy:** All `default*` presets, `small-cache`, and `middle-cache` set
  `RAPT_L1D_WRITEBACK=1` and `RAPT_L1D_MSHRS=4` (`6` in `default-w4` and `default-w4-l2`; `8` in `default-w4-l2-smp2`). Both macros remain overridable.
  L1D has two full-line writeback buffers with per-word dirty masks. Without
  inclusive L2, a captured dirty victim releases its array slot before B, while
  unrelated hits and refills continue. A request behind a buffered physical
  line yields MSHR arbitration until a write response permits another check.
  A full queue stalls victim capture. A failed B response retains queued data until reset.
  With L1D MSHRs and a non-inclusive link
  (`RAPT_L1D_STORE_MERGE`, on by default), a cacheable store miss is acknowledged
  when its word and byte enables enter the MSHR for that line, and the refill
  merges around those bytes. A line that holds store bytes survives a flush.
  A replayable load issues its read first, and its victim moves to the writeback
  queue when the refill installs. The cache captures dirty words of the same
  physical line before issuing the read. Device and other nonallocating writes
  wait for queued writebacks and for store bytes in MSHRs. With store merging
  disabled, stores wait for conflicting refills. An inclusive L1D client also
  waits for all queued writebacks before accepting a local store.
  A store to a line whose install is still queued waits for the install, so it
  completes as a local hit and updates the resident copy. Inclusive L2 victim
  Release/ReleaseAck and Probe operations retain their serialized ownership
  protocol. In that mode MSHR refills acquire the L2 D-client mark, and a
  Release invalidates any retained refill copy. In non-inclusive banked L2, reads that
  stay within one line can pass known buffered write hits in other sets.
  Streaming reads issue one word per cycle when the next bank is available.
  Fences and coherence wait for dirty resident data and queued writebacks.
  Instruction and data walkers trigger dirty
  publication when their PTE reads reach the bus. Earlier bus stores retain
  their response ownership, and new stores wait while a walk is active. A store
  that waited for a DMA access goes before the next instruction-side PTE read. For
  non-coherent DMA, software publishes dirty lines before handing them to a device
  and invalidates device-written lines before the CPU reads them.
- **I/O-coherent DMA.** The native I/O SoC enables the cluster's `WithCoherentDma` port
  for the VirtIO NIC and QEMU bridge. It accepts one AXI read burst and one write burst
  at a time within the configured RAM window. Before each cacheable write, the hub
  probes all L1Ds and clears matching reservations. With write-back L1D it also probes
  before reads and waits for every dirty word to reach L2 or memory. DMA byte strobes
  then update the current word, including on a partial-line write. A stalled DMA response
  releases the memory link for CPU traffic. A failed dirty writeback retains the data,
  raises `writeback_error_o`, and returns DMA errors until reset.
- **Translation and protection:** The fully associative ITLB has 16 entries by
  default. Load and store DTLB replicas each have 64 entries with two-way set
  associativity. Host misses share a 512-entry four-way L2 TLB (1024 entries in
  `default-w3`/`default-w4`) before the
  separate instruction and data page-table walkers. RV64 guest misses go
  directly to those walkers. PMP checks fetch, data, and PTW accesses. Split
  loads carry their architectural width and each physical fragment's permission
  footprint, which preserves device-width checks for narrower fragments.
- **Cache-block operations:** `cbo.inval`, `cbo.clean`, and `cbo.flush` check the translated address before retirement, then wait for the SQ to drain; invalidation/flush remove matching L1D blocks. `cbo.zero` commits an aligned 64-byte zero descriptor through SQ, allocating and zeroing locally in L1D without redundant outer refill when eligible (otherwise waiting for its final write response). Zicbop prefetch encodings are nonfaulting hints.
- **Bus and cluster link:** `rapt_bus` arbitrates L1I, L1D, and PTW requests inside
  `rapt_memory` and exports `l2_client_if`. The always-present cluster-level
  `rapt_l2_subsystem` contains `rapt_axi_master`, which defaults to eight outstanding
  reads. Without an L2 cache, `RAPT_POSTED_WRITES` (default four) bounds eligible
  cacheable writes in flight. Write-through stores may complete at bus capture;
  buffered writebacks retain data until their matching B response. Other writes
  wait for older posted responses and complete on B. Reads cannot overtake a
  posted write to the same line; uncacheable reads wait for all posted writes.
  RV64 `default` and `default-w4-l2` select `RAPT_MEM_DATA_W=128`.
  The RV64 override is 64 bits and RV32 uses 32 bits. Each 64-byte line
  occupies four, eight or sixteen beats respectively. Addresses, MMIO and
  probe responses retain architectural width.
  With a non-inclusive write-back L2, a buffered L1D victim can issue up to
  one line of scalar writes ahead of B (eight on RV64 or sixteen on RV32).
  A fully dirty wide victim uses one AW, four W beats and one B. Sparse
  writes keep per-word strobes. The bus retains the line hazard until the
  last response and the hub drains these writes before granting DMA.
  Ordinary store queue writes still wait for B. A failed early-acknowledged
  store reports its line to L1D. The optional L2 cache and the two-entry
  outer AXI R buffer also live in `rapt_l2_subsystem`.
  `L2LinkConfig.store_writeback` enables that buffer. `default` bypasses it.
- **Optional L2** in `default-l2`, `default-w4-l2` and `chip64-rva23` has
  512 KiB, eight ways, 1024 sets and 64-byte lines. `default-w4-l2-smp2`
  has 256 KiB with 512 sets. Eight directory SRAMs hold tag, state, dirty
  and client metadata. A wide beat accesses two adjacent 64-bit data banks
  under one grant. Addresses beyond the cacheable aperture bypass L2.
- **L2 reads** interleave outer responses by ID and return the critical scalar word early.
  The banked L2 defaults to three normal MSHRs in RV32 and five in RV64.
  RV64 `default-w4-l2` selects eight. Set `RAPT_L2_NORMAL_MSHRS=5` to compare
  the two RV64 capacities with the same prefetcher. The scheduler reserves two
  additional contexts for BC and C. With three, five or eight normal MSHRs,
  the shared secondary buffer has 15, 21 or 30 queues and 35, 33 or 30 entries,
  respectively. Slot 7 uses outer read ID 8 because the debug SBA owns ID 7.
- **L2 prefetching** tracks four forward physical line streams. An instruction
  miss starts a stream immediately. Data accesses must first demonstrate a
  one-line stride. Useful prefetched hits and merged reads can grow the window
  from two to four lines. Misses and refill pressure reduce lookahead. Streams
  can cross 4 KiB boundaries within the cacheable physical address range.
  Prefetches leave at least one normal MSHR available for demand reads.
- **L2 coherence** reuses metadata for same-tag requests and reads the directory
  again for different tags. A foreign Get probes a Trunk L1D owner before
  reading its latest data. C Release can pre-empt a waiting victim/CBO Probe
  and forward its updated dirty/client metadata. The main L1D invalidates its
  copy on a probe. Retained Branch copies and permission upgrades are disabled.
- **L2 writes** use a Put FIFO and an ordered B queue, each with
  `RAPT_L2_WBUF_DEPTH` entries (32 for `default-w4-l2`, otherwise 40 by default).
  At depth 32 on RV64, each 64-bit slice of the Put payload occupies a
  synchronous 1R1W SRAM. A new head can bypass the SRAM on an empty queue
  or a simultaneous pop and push with one entry. On a bufferable scalar
  miss the L2 gathers consecutive writes to the same
  line with matching cache attributes and client class. Each accepted address
  or data beat renews a three-cycle window. A conflicting request, a full
  response queue or a timeout closes the group. A pending address whose data
  arrives late gets a fresh directory lookup. Every write retains its own B
  slot and ID, including when the group reports an error.
  Scalar groups and allocating bursts track byte enables per line, with the
  newest write winning each byte. Complete coverage skips the outer read.
  Partial misses merge a refill. The L2 still probes a resident owner when
  required and completes any dirty victim writeback before replacement.
  Non-bufferable writes forward and update resident data only after a successful B.
  Scalar writes of the L1D never probe the L1D itself because it answers probes
  only after the B of its writeback.
- **L2 limits:** The reserved scheduler and connected C Release paths do not implement general
  nested BC/C transitions or independently executing allocated Put lists. Only the L1D is a
  probe-capable client. CBO write-back failures retain dirty data and stall maintenance; there
  is no software-visible CBO error report, and a later eviction error cannot be attributed to
  an already completed store. These limits and FPGA timing acceptance are tracked separately
  from the passing functional regressions.

On `default*`, `large`, and `chip64-rva23` presets, a 32-entry Store-Set Lite memory-dependence
predictor (`rapt_lsu_store_set`, `RAPT_LSU_MDP_ENTRIES=32`) lets younger cacheable loads
predicted independent issue to L1D past older unresolved plain stores and loads while gating early
broadcast until they resolve. Any resolved address overlap invalidates and replays the
speculative load cleanly inside the IOQ with zero pipeline flush and trains the PC-indexed
saturating table (with periodic decay); set `RAPT_LSU_MDP_ENTRIES=0` for conservative waiting.
L1I uses next-line and 8-entry FDIP target prefetching (`RAPT_L1I_PREFETCH`), and L1D trains eight signed line offsets against a 16-entry recent-request table
(`RAPT_L1D_PREFETCH`). A high-confidence prediction can cross a 4 KiB boundary via virtual-space
translation on idle DTLB Port B or within a readable host superpage, passing a fresh physical read
permission and cacheability check. Set `RAPT_L1D_CROSS_PAGE_PF=0` to keep predictions within
4 KiB or `RAPT_L1D_BOP=0` to select the page-local IP-stride predictor.

On a host Sv39 or Sv48 walk, an eight-entry page-walk cache can reuse a level-1
non-leaf PTE to start at the leaf table (skipping levels 3/2/1 in Sv48 or 2/1 in Sv39). The walker checks the leaf PTE
and its permissions on each such walk. Instruction and data walkers probe the L1D for every
implicit PTE read that passes PMP/PMA. They share its demand tag and SRAM ports. A resident
word can supply a dirty software PTE update directly. A missing word uses the coherent bus path.

### RV64 guest translation and traps

With H enabled, the core runs a hypervisor in HS-mode and a guest in VS/VU-mode.
For guest fetches and data accesses, `vsatp` selects Sv39, Sv48, or Bare for the
VS-stage translation. `hgatp` selects Sv39x4, Sv48x4, or Bare for the G-stage. When both
stages are active, the walker also translates each VS-stage PTE access through
the G-stage. Svnapot permits 64 KiB leaf mappings, and Sv48 adds 512 GiB terapages.

Guest misses bypass the shared L2 TLB. The instruction and data L1 TLBs
distinguish native, two-stage, and G-stage-only translations and retain
G-stage permissions for hits. The `hgatp` VMID field reads as zero. A write to
`hgatp` flushes the L1 translation caches. HFENCE and HINVAL invalidate cached
guest translations.

HLV, HLVX and HSV access guest memory from the hypervisor. Guest page faults
carry the faulting address and indicate whether the fault occurred while
reading a VS-stage PTE. The CSR block reports guest-physical fault
information through `htval` or `mtval2` for traps delivered to HS or M.
Delegation controls which traps and interrupts reach VS.

## Recovery and platform control

A nonfaulting branch misprediction produces a registered oldest-owner recovery transaction containing its ROB slot, allocation generation, target, and checkpoint identity. The announcement does three things at once:
- The rename checkpoint restores the predictor's GHR/PHR.
- IFU and FQU discard their younger fetch state.
- IFU redirects to the target with an L1I pre-read.

While `recovery.pending` is set, fetch fills FQU from the target, allocation pauses and older
instructions continue. On fast rewind, the ROU drops younger ROB entries, the issue queues
cancel their younger owners, and integer and FP rename restore the branch checkpoint.
The target path can then enter rename while older instructions remain live. A younger FP
writer can have completed by this point. Restoring the FP map makes its result unreachable.
A younger in-flight LSU request can defer fast rewind until its response is safe to discard.

When recovery reaches retirement first, the precise flush rebuilds both speculative maps from
their committed state. A clean retirement of the announced branch preserves the target stream
in IFU and FQU. An older trap, interrupt or superseding redirect takes precedence. Correctly
resolved branches release their checkpoints independently. Producer cancellation and checks
on ROB owner and generation protect reused destinations from late completions.

The CSR file holds privilege, trap delegation, translation, and counter state
(including Priv v1.11 `mcountinhibit` for `mcycle`, `minstret`, and `mhpmcounter3`).
On RV64 with H it also holds the guest status, trap and translation CSRs.
Sstc compares `stimecmp` with CLINT time and `vstimecmp` with guest time
(`time + htimedelta`). The Sscofpmf path raises a local overflow interrupt
for `mhpmcounter3` and filters that counter by execution mode.
Eight PMP entries implement TOR and NAPOT at the default 4 KiB granularity across 16
architectural CSR slots; slots 8-15 read as zero and ignore writes. NA4 is available only
with an explicit four-byte-grain configuration. The cluster routes CLINT timer/software
interrupts, PLIC external interrupts, and a DesignWare-compatible watchdog (`rapt_dw_wdt`)
to the core and reset subsystem. CLINT supplies `mtime`, `mtimecmp`,
and `msip`; PLIC has 31 sources and M/S contexts by default. The PLIC window accepts
naturally aligned 32-bit ordinary loads/stores; other ordinary widths fault before a device access.

RNU owns the speculative register map and free-register state. CSR observers read the machine trap-vector base through `csr_bcast.mtvec`.

## Default configuration

These values refer to `rtl/configs/default/rapt_config.svh`, shared defaults in `rtl/include/rapt.svh`, and top-level parameter defaults; other presets and command-line overrides can differ.

`small-cache` and `middle-cache` each have 128 KiB L1I and L1D caches with
64-byte lines. L1I uses 1024 sets and two ways; L1D uses 64 sets and 32 ways to
keep its index within a 4 KiB page. `small-cache` retains the one-wide small
core, ROB 4, integer PRF 48, SQ 4, and bimodal prediction. It enables L1D
write-back, 16-entry fully associative L1 TLBs, and a 64-entry shared L2 TLB.
`middle-cache` uses two-wide ordered stages, ROB 16, integer PRF 64, SQ 8,
TAGE, write-back L1D, and 8-entry L1 TLBs without an L2 TLB. Both disable
the L2 data cache. Select the preset explicitly; FPGA timing and utilization
depend on the board and build constraints.

| Item | Default |
| --- | --- |
| XLEN | RV32; `-DRAPT_RV64` selects RV64 |
| Physical address | 32 bits by default in both modes; RV64 `RAPT_PADDR_BITS` supports 32-38 |
| Stored PC | 32 bits (RV32); 64 bits on RV64 with H enabled (`49` bits sign-extended when H is off unless `RAPT_PC_FULL_WIDTH` is set) |
| Ordered widths | Decode 2, rename 2, dispatch 2, commit 2 |
| Integer issue | 2 ports; CSR/system on port 0; 6 completion endpoints (`N+4`) |
| Fetch | Six-halfword L1I lookahead; no IFU response register |
| Ordered buffers | FQU 4, RNQ 8, `rename_pipe` 4, operand stage 2, UOQ 8 |
| Window | ROB 32 (4-bit generation), integer PRF 64, direct prefix dispatch, branch checkpoints 12 |
| Execution queues | ALQ 8, BRQ 8, MDQ 4 (radix-8 DIV), FPQ 8, IOQ 8 (decoupled Load/Store AGU, 8-entry store-data cache), unified SQ 8, 32-entry Store-Set Lite MDP |
| Floating point | F/D/Zfhmin and RV64 Zfa with 4-stage FMA and 32 FPRs mapped into 64 physical registers |
| Vector | V 1.0, VLEN=128, ELEN=64, 1R1W banked VRF; single ROB-head owner (`default-w4*`, `large`, `chip64-rva23`: 4-entry VIQ + VLSU/VALU chaining) |
| RV64 supervisor profile | RVA23S64 with Sha/H, Sv39/Sv48 and Sv39x4/Sv48x4 guest translation |
| Branch prediction | TAGE (1024 bimodal + 3 x 1024 tagged, 5/18/64 hist), side conditional query of the same TAGE, 512-entry four-way BTB, 32-entry ITT, 32-entry loop predictor, 8-entry RAS |
| L1I | 16 KiB, four-way, 64 sets, 64-byte lines, 32-byte refill sector, hit-under-prefetch, next-line + 8-entry pure-DFF FDIP target prefetcher |
| L1D | 16 KiB, four-way, 64 sets, 64-byte lines, write-back, 4 MSHRs (`6` in `default-w4` / `default-w4-l2`; `8` in `default-w4-l2-smp2`), 2 writeback buffers, 16-entry best-offset load prefetcher, Sv32/Sv39/Sv48 miss replay |
| TLB | ITLB 16 (fully associative), DTLB 64 (two-way, replicated load/store lookup); shared four-way L2 TLB 512 (`1024` in `default-w3`/`default-w4*`/`default-w8`) |
| L2 | No cache: the L2 subsystem only bridges to AXI (`default-l2`, `default-w4-l2` and `chip64-rva23` add 512 KiB, `default-w4-l2-smp2` adds 256 KiB) |
| AXI master | In `rapt_l2_subsystem`: 4-bit ID, XLEN-bit data, up to 8 reads; up to 4 eligible cacheable writes without L2; buffered writebacks complete on B |
| PMP / PLIC / WDT | 8 PMP entries in 16 CSR slots; 31 PLIC sources, M/S contexts; DesignWare-compatible WDT |

The `default*` presets use a 16-entry fully associative ITLB and 64-entry,
two-way DTLB replicas. `large` uses ITLB 32 and DTLB 64/two-way.
`small`/`formal` use 4 entries and `middle`/`middle-cache` use 8 entries in
both levels of L1 translation. `small-cache` uses 16 entries. All of these
presets use fully associative DTLBs (`WAYS=0`).

The instruction and data miss paths share one **512-entry, four-way L2 TLB**
(`1024` entries in `default-w3`/`default-w4*`/`default-w8`), implemented by `rapt_l2tlb` and the
`rapt_cached_ptw` adapters. It is enabled in all `default*` presets, `large`, `chip64-rva23`,
and `formal`; `small-cache` uses a 64-entry instance. `small`, `middle`, and
`middle-cache` set `RAPT_L2TLB_ENTRIES=0` and bypass it. This setting is
independent of the L2 data-cache enable.

The low VPN bits index the set table (7 bits for 512-entry/4-way; 8 bits for
1024-entry/4-way). A single synchronous payload port
arbitrates instruction/data lookups and fills in round-robin order. An L1
host translation miss first probes this table. A hit refills the requesting L1
TLB, and a miss starts its page-table walker. Superpage results are cached as
resolved 4 KiB subpages. Tags include ASID (ignored for global mappings),
page-table root, Sv48 mode bit, PBMTE and SBE. Keeping the root in global tags conservatively
prevents reuse across different roots. Cached PTE flags and the full
architectural PPN preserve permission, Svade A/D, PBMT and physical-address
checks. Access faults and page faults are not cached.

Committed SFENCE.VMA and SINVAL.VMA use address/ASID-selective invalidation in
both L1 TLBs and the shared L2 TLB by default (`RAPT_SFENCE_SELECTIVE=1`).
An ASID-specific fence preserves global mappings; an address-specific fence
also matches every cached fragment of the corresponding superpage. Full fences
and `RAPT_SFENCE_SELECTIVE=0` invalidate all entries. Invalidation takes priority
over fills. `RAPT_SFENCE_KEEP_STATE=3` independently preserves caches and predictor
state across translation fences; it does not weaken translation invalidation or
ordering. A cancelled walk drains an already accepted PTE read without
refilling either level. The dedicated per-word IO instruction-fetch translation
path continues to use its own walker directly. Standalone L1 cache instances
default to `L2Tlb=0`; `rapt_memory` enables and connects the shared table according
to the preset. No frequency, area or workload improvement is implied by these
capacity settings.

## Optional L1D capacities

The standard presets keep their cache capacities. Override the default preset's
`RAPT_L1D_N_WAYS` and `RAPT_L1D_NRU` defines to select these variants:

| Defines with `RAPT_CONFIG=default` | Capacity | Ways | Replacement | 64-bit data banks | Rows per bank |
|---|---:|---:|---|---:|---:|
| `none` | 16 KiB | 4 | tree PLRU | 8 | 256 |
| `RAPT_L1D_N_WAYS=8` | 32 KiB | 8 | tree PLRU | 8 | 512 |
| `RAPT_L1D_N_WAYS=16` | 64 KiB | 16 | tree PLRU | 16 | 512 |
| `RAPT_L1D_N_WAYS=8, RAPT_L1D_NRU=1` | 32 KiB | 8 | NRU | 8 | 512 |
| `RAPT_L1D_N_WAYS=16, RAPT_L1D_NRU=1` | 64 KiB | 16 | NRU | 16 | 512 |

All use 64 sets and 64-byte lines in RV32 and RV64, so the set index stays in the
4 KiB page offset. `RAPT_L1D_WAYS` overrides a preset's way count; without it the
existing `RAPT_L1D_N_WAYS` applies. `RAPT_L1D_NRU=1` selects NRU; zero keeps the
existing replacement policy, including `RAPT_CACHE_LRU` when set.

NRU keeps one recent bit per way. An A-channel tag hit or installation marks its
way recent; when every way becomes recent, only the latest way stays marked.
Replacement chooses the first cold way after checking matching and invalid
entries. Hit and installation updates are mutually exclusive, so one indexed
write port suffices. B probes keep the existing read-only replacement behavior.

The data array reads one 64-bit chunk across ways, or a complete line of one way,
on the next clock edge; RV32 selects either half of the chunk. Every bank uses
`rapt_sram_1rw`, including byte write enables and blocked-write address
reservation. The four-way geometry compacts chunk rows modulo four to avoid unused
SRAM rows. Use a distinct `BUILD_PROFILE` for each define combination so simulator artifacts
stay isolated:

```sh
make build-rv64 RAPT_CONFIG=default BUILD_PROFILE=l1d64-nru \
  VFLAGS="-DRAPT_L1D_N_WAYS=16 -DRAPT_L1D_NRU=1"
make -C synth/yosys structure-check MODULE=l1d RAPT_CONFIG=default \
  EXTRA_DEFINES="-DRAPT_L1D_N_WAYS=16 -DRAPT_L1D_NRU=1"
```

Focused checks are
`verilator-l1d-data`, `verilator-l1d-shared-tags`, `verilator-l1d-nru`, and the
existing L1D writeback/refill families in `verification/Makefile`.
