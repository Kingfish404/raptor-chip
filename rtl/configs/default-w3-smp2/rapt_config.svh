`ifndef RAPT_CONFIG_SVH
`define RAPT_CONFIG_SVH

// default-w3-smp2: Dual-hart SMP variant of `default-w3` (KU15P widest 2-core full-RVA23 target).
`ifndef RAPT_NHARTS
`define RAPT_NHARTS 2
`endif

// Application presets include V 1.0 (VLEN=128, ELEN=64).
// Define RAPT_NO_VPU to build the scalar configuration explicitly.
`ifndef RAPT_NO_VPU
`ifndef RAPT_V_EXTENSION
`define RAPT_V_EXTENSION
`endif
`endif

/**
 * default-w3 experimental preset: three decode, rename, dispatch and commit
 * lanes with two integer issue ports. Cache geometry, predictor capacity and
 * queue depths follow default-w4; early load/store-follower paths are retained.
 *
 * The 10-lane dispatch window contains four ranked ROB owners, three carried
 * allocations and three live allocations. ROB/PHY remain 32/64. RNQ/UOQ and
 * operand spill each hold eight entries; the rename pipeline holds six.
 *
 * Three-lane stream queues use the current flop-payload implementation even
 * when RAPT_FPGA_STREAM_BRAM is enabled; its banked path requires power-of-two
 * widths of at least four. A smaller ordered width is not a measured PPA gain.
 *
 * Use RAPT_CONFIG=default-w3 for simulation and ordinary FPGA module flows.
 * The fixed RV64 netboot flow currently gives only default-w4 unregistered
 * fetch/load responses and an extra 1 ns setup margin. Its other-preset policy
 * also applies here; align build flags/constraints before PPA comparisons.
 * Performance and whole-board timing/utilization require separate validation.
 */
/**
 * Architecture (arch) Parameters
 * @param RAPT_XLEN: Width of an integer register in bits
 * @param RAPT_M_EXTENSION: M Extension
 */
// To select RV64: define RAPT_RV64 via compiler flag (-DRAPT_RV64)
// Default is RV32 when RAPT_RV64 is not defined
`ifdef RAPT_RV64
`define RAPT_XLEN 64
`ifdef RAPT_V_EXTENSION
`define RAPT_MISA 'h800000000034112f
`else
`define RAPT_MISA 'h800000000014112f
`endif
`else
`define RAPT_XLEN 32
`ifdef RAPT_V_EXTENSION
`define RAPT_MISA 'h4034112f
`else
`define RAPT_MISA 'h4014112f
`endif
`endif
`define RAPT_M_EXTENSION 'h1

// RV64 physical-address capacity: 32..38 bits; RV32 remains 32 bits.
// The platform PMA map stays 32-bit, including its all-ones Bare alias.
`ifdef RAPT_RV64
`ifndef RAPT_PADDR_BITS
`define RAPT_PADDR_BITS 32
`endif
`endif


/**
 * Microarchitecture (uarch) Parameters
 * @param RAPT_M_FAST: M Extension Fast Mode (one cycle)
 *
 * @param L1I_LINE_LEN: L1I Line Length
 * @param L1I_LEN: L1I Length (Size)
 *
 * @param IQ_SIZE: Issue Queue Size
 * @param ROB_SIZE: ReOrder Buffer Size
 *
 * @param RS_SIZE: Revervation Station Size
 * @param IOQ_SIZE: In-Order Queue Size
 *
 * @param SQ_SIZE: Store Queue Size
 * @param L1D_LEN: L1D Length (Size)
 */

`define RAPT_M_FAST 'h1

// Branch predictor
`define RAPT_PHT_SIZE 1024
`define RAPT_BTB_SIZE 512
`define RAPT_BTB_WAYS 4
`define RAPT_RSB_SIZE 16

// Direction-predictor (DIRP). The default is TAGE for the best IPC;
// alternatives are kept for ablation / low-area builds.
//   RAPT_BPU_DIRP_TAGE     — bimodal base + 3 tagged tables, history 8/16/64
//   RAPT_BPU_DIRP_GSHARE   — PC XOR GHR indexed 2-bit counters
//   RAPT_BPU_DIRP_BIMODAL  — PC-only 2-bit counters (default if none set)
//   RAPT_BPU_DIRP_STATIC   — always-not-taken (control reference)
`define RAPT_BPU_DIRP_TAGE

// Shared RV32/RV64 OoO window sizing for simulation and FPGA.
// ROB is the primary in-flight window. With RAPT_FETCH_LOOKAHEAD, ROB_SIZE must
// be a power of two (the BPU tracks 2 * ROB_SIZE predictions). PHY only has to
// exceed the 32 arch regs; 32 + ROB_SIZE avoids rename stalls on free registers.
`ifndef RAPT_RIQ_SIZE
`define RAPT_RIQ_SIZE 8
`endif
`ifndef RAPT_IIQ_SIZE
`define RAPT_IIQ_SIZE 8
`endif
`ifndef RAPT_ROB_SIZE
`define RAPT_ROB_SIZE 64
`endif
`ifndef RAPT_STEER_SCAN_ENTRIES
`define RAPT_STEER_SCAN_ENTRIES 14
`endif

`ifndef RAPT_OPERAND_SPILL_ENTRIES
`define RAPT_OPERAND_SPILL_ENTRIES 32
`endif

// ALQ is shared by both integer issue ports; IOQ feeds the scalar LSU.
`ifndef RAPT_RS_SIZE
`define RAPT_RS_SIZE 12
`endif
`ifndef RAPT_BRQ_SIZE
`define RAPT_BRQ_SIZE 12
`endif
`ifndef RAPT_IOQ_SIZE
`define RAPT_IOQ_SIZE 16
`endif
`ifndef RAPT_BRANCH_CHECKPOINTS
`define RAPT_BRANCH_CHECKPOINTS 24
`endif

// Unified SQ (Phase A): one queue holds a store from execute to drain
// (committed coloring), replacing the former split STQ(8)+SQ(8).  16 entries
// preserve the former aggregate capacity and move toward the Phase A target.
`ifndef RAPT_SQ_SIZE
`define RAPT_SQ_SIZE 16
`endif

// Hit-under-miss (Phase A2): while a load miss waits on the bus refill, the
// idle L1D SRAM read port serves a second best-effort load (B channel).
// Bare-mode only; B completes only on a clean cacheable hit or SQ forward,
// everything else retries via the trap-owning A channel.
`define RAPT_LSU_HUM

// Store-Set Lite memory dependence predictor: 32-entry x 2-bit PC table for
// flush-free speculative load bypass past older unresolved stores (0 disables).
`ifndef RAPT_LSU_MDP_ENTRIES
`define RAPT_LSU_MDP_ENTRIES 32
`endif

// Retain early load completion and store-following retirement paths.
`ifndef RAPT_IOQ_LOAD_RESPONSE_STAGE
`define RAPT_IOQ_LOAD_RESPONSE_STAGE 0
`endif

`ifndef RAPT_TAGE_BIM_BITS
`define RAPT_TAGE_BIM_BITS 10
`endif
`ifndef RAPT_TAGE_INDEX_BITS
`define RAPT_TAGE_INDEX_BITS 10
`endif

// RVFI: RISC-V Formal Interface for formal verification.
// Adds RVFI output ports to the core; enable only for riscv-formal checks.
// `define RAPT_RVFI

// Ordered stage widths are authoritative and independently overrideable.
`ifndef RAPT_INTEGER_ISSUE_PORTS
`define RAPT_INTEGER_ISSUE_PORTS 2
`endif
`ifndef RAPT_INTEGER_SYSTEM_PORT
`define RAPT_INTEGER_SYSTEM_PORT 0
`endif
`ifndef RAPT_DECODE_WIDTH
`define RAPT_DECODE_WIDTH 3
`endif
`ifndef RAPT_RENAME_WIDTH
`define RAPT_RENAME_WIDTH 3
`endif
`ifndef RAPT_DISPATCH_WIDTH
`define RAPT_DISPATCH_WIDTH 3
`endif
`ifndef RAPT_COMMIT_WIDTH
`define RAPT_COMMIT_WIDTH 3
`endif
`ifndef RAPT_FETCH_LOOKAHEAD
`define RAPT_FETCH_LOOKAHEAD
`endif
// Keep the eight-halfword lookahead window; the IFU emits at most three
// instructions per cycle and retains any unconsumed suffix.
`define RAPT_FETCH_WIDE

`define RAPT_REG_SIZE 32 // 32 registers

`define RAPT_REG_LEN $clog2(`RAPT_REG_SIZE) // Register Length

// Shared simulation/FPGA default. Explicit overrides remain available for
// parameterized verification; PHY must still cover the configured ROB.
`ifndef RAPT_PHY_SIZE
`define RAPT_PHY_SIZE 96 // total physical registers, including architectural mappings
`endif
`define RAPT_PHY_LEN $clog2(`RAPT_PHY_SIZE)

// Cache line size is a byte-level configuration. Keep it invariant across
// RV32/RV64; individual caches derive XLEN-word counts.
`define RAPT_CACHE_LINE_BYTES 64

// L1I (64 B line * 64 sets * 4-way = 16 KiB).
// Each way spans one 4 KiB page: virtual and physical indices coincide.
`define RAPT_L1I_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / 4)
`define RAPT_L1I_LEN 6
`define RAPT_L1I_N_WAYS 4
// Refill 32 B per L1I miss (8 x RV32 words). This covers most sequential
// fetch sectors while avoiding the request pressure of a full-line refill.
`ifndef RAPT_L1I_REFILL_WORDS
`define RAPT_L1I_REFILL_WORDS 8
`endif

// L1D (64 B line * 64 sets * 4-way = 16 KiB, VIPT-safe for RV32/RV64).
`define RAPT_L1D_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / (`RAPT_XLEN / 8))
`define RAPT_L1D_LEN 6
`define RAPT_L1D_N_WAYS 4
// Dirty data is published at fences, PTW coherence points and eviction.
`ifndef RAPT_L1D_WRITEBACK
`define RAPT_L1D_WRITEBACK 1
`endif
// Four physical-line refills may overlap after translation; IOQ replays on wake.
`ifndef RAPT_L1D_MSHRS
`define RAPT_L1D_MSHRS 4
`endif

// ITLB remains fully associative. Data WAYS=0 keeps CAM; WAYS=1/2 indexes
// replicated tables for simultaneous load/store lookup with shared fills.
`define RAPT_ITLB_ENTRIES 16
`define RAPT_DTLB_ENTRIES 64
`define RAPT_DTLB_WAYS 2
// Shared instruction/data second-level translation cache; zero bypasses it.
`define RAPT_L2TLB_ENTRIES 1024
`define RAPT_L2TLB_WAYS 4

// L2 unified cache (between rapt_bus and io_master).
// `define RAPT_L2_EN  // disabled to isolate STA bottleneck
// 16 KiB direct-mapped (256 sets x 64B).  Multi-way support reserved.
`define RAPT_L2_LEN 8            // 256 sets
// 64-byte line (16 x 4B @ RV32, 8 x 8B @ RV64).
`define RAPT_L2_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / (`RAPT_XLEN / 8))
`define RAPT_L2_N_WAYS 1         // direct-mapped (multi-way support reserved)

// Cache SRAM subarray width in bits (matches CVW CACHE_SRAMLEN=128).
// Reduces SRAM instance count and address fanout vs per-word (32-bit) banks.
`define RAPT_CACHE_SRAMLEN 128

`endif
