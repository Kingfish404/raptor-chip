`ifndef RAPT_CONFIG_SVH
`define RAPT_CONFIG_SVH

// Application presets include V 1.0 (VLEN=128, ELEN=64).
// Define RAPT_NO_VPU to build the scalar configuration explicitly.
// Keep a single VIQ entry and native-width memory bus for KU5P.
`ifndef RAPT_VLSU_128
`define RAPT_VLSU_128 0
`endif
`ifndef RAPT_VPU_FP_WIDE
`define RAPT_VPU_FP_WIDE 0
`endif
`ifndef RAPT_VPU_SEG_TRANSPOSE
`define RAPT_VPU_SEG_TRANSPOSE 0
`endif
`ifndef RAPT_VPU_ROW_GATHER
`define RAPT_VPU_ROW_GATHER 0
`endif
`ifndef RAPT_VPU_VIQ_ENTRIES
`define RAPT_VPU_VIQ_ENTRIES 1
`endif
`ifndef RAPT_VPU_CHAINING
`define RAPT_VPU_CHAINING 0
`endif
`ifndef RAPT_NO_VPU
`ifndef RAPT_V_EXTENSION
`define RAPT_V_EXTENSION
`endif
`endif
/**
 * Architecture (arch) Parameters
 * @param RAPT_XLEN: Width of an integer register in bits
 * @param RAPT_M_EXTENSION: M Extension
 */
// To select RV64: define RAPT_RV64 via compiler flag (-DRAPT_RV64)
// Default is RV32 when RAPT_RV64 is not defined
`ifdef RAPT_RV64
`define RAPT_XLEN 64
`ifndef RAPT_MEM_DATA_W
`define RAPT_MEM_DATA_W 64
`endif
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
 * @param RAPT_M_FAST: Pipelined multiply (2-cycle latency, 1/cycle throughput); iterative divide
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
`define RAPT_PHT_SIZE 256
`define RAPT_BTB_SIZE 512
`define RAPT_BTB_WAYS 4
`ifndef RAPT_RSB_SIZE
`define RAPT_RSB_SIZE 8
`endif

// Direction-predictor (DIRP). The default is TAGE for the best IPC;
// alternatives are kept for ablation / low-area builds.
//   RAPT_BPU_DIRP_TAGE     - bimodal base + 3 tagged tables, history 5/18/64
//   RAPT_BPU_DIRP_GSHARE   - PC XOR GHR indexed 2-bit counters
//   RAPT_BPU_DIRP_BIMODAL  - PC-only 2-bit counters
//   RAPT_BPU_DIRP_STATIC   - always-not-taken (control reference)
`define RAPT_BPU_DIRP_TAGE
// Larger TAGE tables; non-first conditional branches in a fetch packet query
// the main TAGE instead of a separate weak predictor, and an ordinary
// instruction may follow a predicted-not-taken branch in the same packet.
`define RAPT_TAGE_BIM_BITS 10
`define RAPT_TAGE_INDEX_BITS 10

// Shared RV32/RV64 OoO window sizing for simulation and FPGA.
// ROB is the primary in-flight window. With RAPT_FETCH_LOOKAHEAD, ROB_SIZE must
// be a power of two (the BPU tracks 2 * ROB_SIZE predictions). PHY only has to
// exceed the 32 arch regs; 32 + ROB_SIZE avoids rename stalls on free registers.
`define RAPT_RIQ_SIZE 8
`define RAPT_IIQ_SIZE 8
`ifndef RAPT_ROB_SIZE
`define RAPT_ROB_SIZE 32
`endif
`define RAPT_OPERAND_SPILL_ENTRIES 16

// Scheduler: RS / IOQ to feed both ALU pipes plus pipelined MUL.
`define RAPT_RS_SIZE 8
`ifndef RAPT_BRANCH_CHECKPOINTS
`define RAPT_BRANCH_CHECKPOINTS 12
`endif
`define RAPT_IOQ_SIZE 8

// Unified SQ: 8 entries halve the dual-port forwarding CAM and routing
// congestion while preserving >99.9% of CoreMark/SPEC IPC.
`ifndef RAPT_SQ_SIZE
`define RAPT_SQ_SIZE 8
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
`define RAPT_DECODE_WIDTH 2
`endif
`ifndef RAPT_RENAME_WIDTH
`define RAPT_RENAME_WIDTH 2
`endif
`ifndef RAPT_DISPATCH_WIDTH
`define RAPT_DISPATCH_WIDTH 2
`endif
`ifndef RAPT_COMMIT_WIDTH
`define RAPT_COMMIT_WIDTH 2
`endif
`ifndef RAPT_IFU_HINT_BITS
`define RAPT_IFU_HINT_BITS 11
`endif
`define RAPT_FETCH_LOOKAHEAD

`define RAPT_REG_SIZE 32 // 32 registers

`define RAPT_REG_LEN $clog2(`RAPT_REG_SIZE) // Register Length

// Shared simulation/FPGA default. Explicit overrides remain available for
// parameterized verification. 64 total entries leave 32 rename destinations
// beyond the architectural mappings; allocation stalls safely when exhausted.
`define RAPT_PHY_SIZE 64 // total physical registers, including architectural mappings
`define RAPT_PHY_LEN $clog2(`RAPT_PHY_SIZE)

// Cache line size is a byte-level configuration. Keep it invariant across
// RV32/RV64; individual caches derive XLEN-word counts.
`define RAPT_CACHE_LINE_BYTES 64

// L1I (64 B line * 64 sets * 4-way = 16 KiB).
// Set index plus line/word offset stays inside the 4 KiB page offset, so
// virtual and physical indices coincide (VIPT-safe for RV32/RV64).
`define RAPT_L1I_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / 4)
`ifndef RAPT_L1I_LEN
`define RAPT_L1I_LEN 6
`endif
`ifndef RAPT_L1I_N_WAYS
`define RAPT_L1I_N_WAYS 4
`endif
// Refill 32 B per L1I miss (8 x RV32 words). This covers most sequential
// fetch sectors while avoiding the request pressure of a full-line refill.
`ifndef RAPT_L1I_REFILL_WORDS
`define RAPT_L1I_REFILL_WORDS 8
`endif

// L1D (64 B line * 64 sets * 4-way = 16 KiB, VIPT-safe for RV32/RV64).
`define RAPT_L1D_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / (`RAPT_XLEN / 8))
`ifndef RAPT_L1D_LEN
`define RAPT_L1D_LEN 6
`endif
`ifndef RAPT_L1D_N_WAYS
`define RAPT_L1D_N_WAYS 4
`endif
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
`ifndef RAPT_L2TLB_ENTRIES
`define RAPT_L2TLB_ENTRIES 512
`endif
`define RAPT_L2TLB_WAYS 4

// L2 unified cache (between rapt_bus and io_master).
// `define RAPT_L2_EN  // disabled to isolate STA bottleneck
// 16 KiB direct-mapped (256 sets x 64B).
`define RAPT_L2_LEN 8            // 256 sets
// 64-byte line (16 x 4B @ RV32, 8 x 8B @ RV64).
`define RAPT_L2_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / (`RAPT_XLEN / 8))
`define RAPT_L2_N_WAYS 1         // direct-mapped

// Cache SRAM subarray width in bits (matches CVW CACHE_SRAMLEN=128).
// Reduces SRAM instance count and address fanout vs per-word (32-bit) banks.
`define RAPT_CACHE_SRAMLEN 128

`endif
