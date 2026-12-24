`ifndef RAPT_SVH
`define RAPT_SVH
`include "rapt_config.svh"

// Memory beats may contain multiple architectural words. Addresses, LSU
// operands and page-table entries retain their architectural widths.
`ifndef RAPT_MEM_DATA_W
`define RAPT_MEM_DATA_W `RAPT_XLEN
`endif

// RV64 application presets with V and F/D implement the RVA23 user profile.
// The scalar and baseline V builds remain selectable for existing platforms.
`ifdef RAPT_RV64
`ifdef RAPT_V_EXTENSION
`ifndef RAPT_NO_VPU
`ifndef RAPT_NO_FPU
`ifndef RAPT_NO_RVA23U64
`define RAPT_RVA23U64
`endif
`endif
`endif
`endif
`endif
`ifdef RAPT_RVA23U64
`ifndef RAPT_NO_RVA23S64
`define RAPT_RVA23S64
`endif
`ifndef RAPT_ZFA
`define RAPT_ZFA
`endif
`ifndef RAPT_ZAWRS
`define RAPT_ZAWRS
`endif
`ifndef RAPT_SSNPM
`define RAPT_SSNPM
`endif
`ifndef RAPT_ZVBB
`define RAPT_ZVBB
`endif
`ifndef RAPT_ZVFHMIN
`define RAPT_ZVFHMIN
`endif
`ifndef RAPT_ZVKT
`define RAPT_ZVKT
`endif
`ifndef RAPT_ZICCLSM_VECTOR
`define RAPT_ZICCLSM_VECTOR
`endif
`ifndef RAPT_NO_ZKN
`ifndef RAPT_ZKN
`define RAPT_ZKN
`endif
`endif
`endif
`ifdef RAPT_RVA23S64
`ifndef RAPT_SVNAPOT
`define RAPT_SVNAPOT
`endif
`ifndef RAPT_SSCOFPMF
`define RAPT_SSCOFPMF
`endif
`ifndef RAPT_SMSTATEEN
`define RAPT_SMSTATEEN
`endif
`ifndef RAPT_SMNPM
`define RAPT_SMNPM
`endif
`ifndef RAPT_NO_H_EXTENSION
`ifndef RAPT_H_EXTENSION
`define RAPT_H_EXTENSION
`endif
`endif
`endif

// Vector register geometry is independent of the scalar register width.
// Full V requires ELEN=64 and VLEN>=128; reduced Zve configurations are not
// advertised by the integrated core.
`ifndef RAPT_VLEN
`define RAPT_VLEN 128
`endif
// Set to zero to measure fast vset with exclusive vector compute admission.
`ifndef RAPT_VECTOR_COMPUTE_OVERLAP
`define RAPT_VECTOR_COMPUTE_OVERLAP 1
`endif
`ifndef RAPT_VRF_BANK_BITS
`define RAPT_VRF_BANK_BITS 64
`endif
`ifndef RAPT_VRF_BANKS
`define RAPT_VRF_BANKS 2
`endif
// Decoupled Vector Issue Queue depth (1..4), row-level VLSU <-> VALU chaining,
// shared 128-bit vrgather crossbar, and 32B segment transpose engine.
// Only a full dual-bank VRF and a page-uniform PMP can use paired cache hits.
// Keep the standalone 64-bit port for RV32, scalar and compact configurations.
`ifndef RAPT_VLSU_128
`define RAPT_VLSU_128 0
`endif
`ifdef RAPT_V_EXTENSION
`define RAPT_VLSU_MEM_BITS ((`RAPT_VLSU_128 != 0 && `RAPT_XLEN == 64 && `RAPT_VLEN == 128 \
  && `RAPT_VRF_BANKS == 2 && `RAPT_VRF_BANK_BITS == 64 && `RAPT_CACHE_SRAMLEN >= 128 \
  && `RAPT_L1D_WRITEBACK != 0 && `RAPT_PMP_GRANULARITY_LOG2 >= 12) ? 128 : 64)
`else
`define RAPT_VLSU_MEM_BITS 64
`endif
`ifndef RAPT_VPU_FP_WIDE
`define RAPT_VPU_FP_WIDE 0
`endif
`ifndef RAPT_VPU_VIQ_ENTRIES
`define RAPT_VPU_VIQ_ENTRIES 1
`endif
`ifndef RAPT_VPU_CHAINING
`define RAPT_VPU_CHAINING 0
`endif
`ifndef RAPT_VPU_ROW_GATHER
`define RAPT_VPU_ROW_GATHER 0
`endif
`ifndef RAPT_VPU_SEG_TRANSPOSE
`define RAPT_VPU_SEG_TRANSPOSE (`RAPT_VLSU_MEM_BITS == 128)
`endif
`include "rapt_sva.svh"
// Safe memory-macro control setting for presets without an explicit override.
`ifndef RAPT_SRAM_CTRL_RESET
`define RAPT_SRAM_CTRL_RESET '0
`endif
// Keep expanded instruction words for observation only. Synthesis may opt in.
`ifndef SYNTHESIS
`define RAPT_UOP_HAS_INST
`elsif RAPT_RVFI
`define RAPT_UOP_HAS_INST
`elsif RAPT_KEEP_UOP_INST
`define RAPT_UOP_HAS_INST
`endif
`ifdef RAPT_SVA_ACTIVE
`define RAPT_ROB_NPC_SHADOW
`endif

// SFENCE cache-state preservation: 0 = legacy, 1 = L1D, 2 = L1D + L1I,
// 3 = caches + branch predictors. Translation invalidation and ordering are unchanged.
`ifndef RAPT_SFENCE_KEEP_STATE
`define RAPT_SFENCE_KEEP_STATE 3
`endif

// Preserve unrelated translations across committed SFENCE.VMA/SINVAL.VMA.
`ifndef RAPT_SFENCE_SELECTIVE
`define RAPT_SFENCE_SELECTIVE 1
`endif

// Optional L1D capacity/replacement experiments. The preset still supplies
// today's geometry; explicit overrides keep its set index and line size.
`ifndef RAPT_L1D_WAYS
`define RAPT_L1D_WAYS `RAPT_L1D_N_WAYS
`endif
`ifndef RAPT_L1D_NRU
`define RAPT_L1D_NRU 0
`endif

`ifndef RAPT_L1D_MSHRS
`define RAPT_L1D_MSHRS 0
`endif
// Choose the load predictor and permit explicitly checked superpage crossings.
`ifndef RAPT_L1D_BOP
`define RAPT_L1D_BOP 1
`endif
`ifndef RAPT_L1D_CROSS_PAGE_PF
`define RAPT_L1D_CROSS_PAGE_PF 1
`endif
`ifndef RAPT_L1D_PREFETCH
`define RAPT_L1D_PREFETCH 1
`endif
`ifndef RAPT_L1I_REFILL_WORDS
`define RAPT_L1I_REFILL_WORDS 8
`endif

// Log2 packet successor entries. The 1R1W macro supports 512, 1024 or 2048 rows.
`ifndef RAPT_IFU_HINT_BITS
`define RAPT_IFU_HINT_BITS 11
`endif

// Share the demand predictor with the target queue during a refill.
`ifndef RAPT_FDIP_RUNAHEAD
`define RAPT_FDIP_RUNAHEAD 1
`endif
`ifndef RAPT_FDIP_OVERLAP
`define RAPT_FDIP_OVERLAP 1
`endif
`ifndef RAPT_L1I_PREFETCH
`define RAPT_L1I_PREFETCH 1
`endif
`ifndef RAPT_L1D_WRITEBACK
`define RAPT_L1D_WRITEBACK 0
`endif
// Write-back configurations clean the physical lines needed by observers.
// Override to zero to retain the global-drain implementation.
`ifndef RAPT_L1D_TARGETED_COHERENCE
`define RAPT_L1D_TARGETED_COHERENCE `RAPT_L1D_WRITEBACK
`endif
// Acknowledge cacheable store misses into the L1D MSHR that refills their line.
// Effective only for write-back L1Ds with MSHRs and no L2; zero retains the
// bus write-through path for partial store misses.
`ifndef RAPT_L1D_STORE_MERGE
`define RAPT_L1D_STORE_MERGE 1
`endif
// Skip clean sets during global write-back maintenance.
`ifndef RAPT_L1D_DIRTY_SKIP
`define RAPT_L1D_DIRTY_SKIP `RAPT_L1D_WRITEBACK
`endif
// Replacement policy. CACHE_LRU: L1I/L1D with 2-16 ways use true LRU (2-way
// otherwise toggles on fill; wider sets use tree PLRU). TLB_LRU: ITLB and
// CAM DTLBs use true LRU instead of round-robin, and 2-way DTLB sets record
// the last hit. Zero keeps the previous policies.
`ifndef RAPT_CACHE_LRU
`define RAPT_CACHE_LRU 0
`endif
`ifndef RAPT_TLB_LRU
`define RAPT_TLB_LRU 0
`endif
// Lower-cost tree PLRU for associative TLBs; takes precedence over true LRU.
`ifndef RAPT_TLB_PLRU
`define RAPT_TLB_PLRU 1
`endif
// Per-instance policies: 0 = existing fill order, 1 = true LRU, 2 = tree PLRU.
// Explicit instance selectors override the compatibility-wide policy switches.
`ifndef RAPT_ITLB_POLICY
`define RAPT_ITLB_POLICY (`RAPT_TLB_PLRU ? 2 : (`RAPT_TLB_LRU ? 1 : 0))
`endif
`ifndef RAPT_DTLB_POLICY
`define RAPT_DTLB_POLICY (`RAPT_TLB_PLRU ? 2 : (`RAPT_TLB_LRU ? 1 : 0))
`endif
`ifndef RAPT_DSTLB_POLICY
`define RAPT_DSTLB_POLICY (`RAPT_TLB_PLRU ? 2 : (`RAPT_TLB_LRU ? 1 : 0))
`endif
// Cacheable L1D writes that may issue before prior AXI B responses, without L2.
// Write-through stores may complete at capture; buffered writebacks retain
// their data and complete on B. Zero makes every bus write B-synchronous.
`ifndef RAPT_POSTED_WRITES
`define RAPT_POSTED_WRITES 4
`endif

// FPGA builds may map the integer product into DSPs. Generic/ASIC builds
// retain the fabric inference policy; arithmetic and valid/tag latency agree.
`ifndef RAPT_FPGA_DSP
`define RAPT_FPGA_DSP 0
`endif

// FPGA builds bank wide, immutable issue payloads into distributed RAM.
// Generic and ASIC builds retain the existing flop implementation.
`ifndef RAPT_FPGA_LUTRAM
`define RAPT_FPGA_LUTRAM 0
`endif

// FPGA stream queues with registered-capacity flow control may use synchronous
// block RAM when their geometry provides one read/write port per bank. This
// follows the FPGA memory switch by default, but can be disabled separately.
`ifndef RAPT_FPGA_STREAM_BRAM
`define RAPT_FPGA_STREAM_BRAM `RAPT_FPGA_LUTRAM
`endif

// Capture load responses before completion, wakeup and request selection.
// This also disables speculative live response wakeups across this boundary.
`ifndef RAPT_IOQ_LOAD_RESPONSE_STAGE
`define RAPT_IOQ_LOAD_RESPONSE_STAGE 0
`endif

// Store-Set Lite memory dependence predictor entries in the IOQ.
// 0 disables speculative load bypass past older unresolved stores.
// Power-of-two > 0 enables a PC-indexed 2-bit saturating violation table.
`ifndef RAPT_LSU_MDP_ENTRIES
`define RAPT_LSU_MDP_ENTRIES 0
`endif

// Wide packets can carry a terminating jump past a not-taken conditional.
`ifndef RAPT_FETCH_DUAL_BRANCH
`define RAPT_FETCH_DUAL_BRANCH 1
`endif

`ifndef RAPT_FETCH_DUAL_COND
`define RAPT_FETCH_DUAL_COND 1
`endif

// Register cache responses before instruction packing and auxiliary prediction.
// Keep the extra stage opt-in: it reduces fetch timing pressure, but costs enough
// latency to miss the default CoreMark target. FPGA presets may enable it after
// timing evaluation.
`ifndef RAPT_FETCH_RESPONSE_STAGE
`define RAPT_FETCH_RESPONSE_STAGE 0
`endif

// TAGE base-predictor and tagged-table index widths.
`ifndef RAPT_TAGE_BIM_BITS
`define RAPT_TAGE_BIM_BITS 8
`endif
`ifndef RAPT_TAGE_INDEX_BITS
`define RAPT_TAGE_INDEX_BITS 7
`endif

// Lightweight User-Kernel BPU isolation via architectural VA MSB pc[PcW-1].
// Separates low-half (pc[PcW-1]==0) and high-half (pc[PcW-1]==1) prediction
// domains without XOR folding; enabled by default on RV64.
`ifndef RAPT_BPU_PC_ISOLATION
`ifdef RAPT_RV64
`define RAPT_BPU_PC_ISOLATION 1
`else
`define RAPT_BPU_PC_ISOLATION 0
`endif
`endif

// Physical integer issue topology is independent of every ordered pipeline
// boundary. One selected port carries the system/CSR capability; the remaining
// ports are interchangeable simple-ALU capabilities. The completion fabric
// derives one endpoint per integer port plus branch, memory, MUL/DIV and FP.
`ifndef RAPT_INTEGER_ISSUE_PORTS
`define RAPT_INTEGER_ISSUE_PORTS 2
`endif
`ifndef RAPT_INTEGER_SYSTEM_PORT
`define RAPT_INTEGER_SYSTEM_PORT 0
`endif

// Wide integer operand values for ROB_DP owners live in a compact spill bank,
// not in every ROB slot. Presets declare the intended physical depth; this
// fallback keeps out-of-tree configurations buildable while preserving at
// least one full dispatch group.
`ifndef RAPT_OPERAND_SPILL_ENTRIES
`define RAPT_OPERAND_SPILL_ENTRIES \
  ((`RAPT_ROB_SIZE <= (2 * `RAPT_DISPATCH_WIDTH)) \
    ? `RAPT_ROB_SIZE : (`RAPT_ROB_SIZE / 2))
`endif

// Dispatch window lanes: ranked ROB_DP owners plus one group of carried and
// one group of live allocations. Ranked lanes let the router look past
// blocked domains while still admitting at most RAPT_DISPATCH_WIDTH uops.
`ifndef RAPT_STEER_SCAN_ENTRIES
`define RAPT_STEER_SCAN_ENTRIES \
  (2 * `RAPT_DISPATCH_WIDTH + ((`RAPT_ROB_SIZE < 8) ? `RAPT_ROB_SIZE : 8))
`endif

// ROB slot numbers are recycled.  Carry an allocation generation beside the
// slot through dispatch, issue and completion so the ROB can distinguish a
// current owner from a delayed result left by an older use of the same slot.
// This is an identity discriminator, not by itself a cancellation protocol:
// a future selective-recovery implementation must still prevent wrap while a
// killed producer can remain outstanding.
`ifndef RAPT_ROB_GENERATION_BITS
`define RAPT_ROB_GENERATION_BITS 4
`endif

// Circular ROB order from head: true when index x is strictly younger than
// owner. On the same side of the wrap point the indices compare directly;
// across it, x is younger exactly when it lies before head. Width-generic.
`define RAPT_ROB_YOUNGER(x, owner, head) \
  ((((x) < (head)) == ((owner) < (head))) ? ((x) > (owner)) : ((x) < (head)))

// Rename checkpoints are allocated to control-flow uops and released on
// resolution.  They are a distinct resource from ROB entries: capacity
// pressure stops at the ordered rename boundary instead of silently dropping
// recovery state.
//
// Cost is deliberately kept bounded in this count. Every entry stores a
// GHR/PHR history snapshot, a conditional-branch flag and an `Entries`-wide
// control-flow ancestry mask; MAP/free state is not snapshotted, because the
// precise retirement flush rebuilds it from the committed RAT. Restore reads
// the history through an `Entries`-way mux cone. The ancestry mask alone makes
// the array quadratic. Sixteen entries hold the array at half the 32-entry
// flip-flop count and halve the restore mux depth on FPGA. Override with a
// larger count in a preset that trades area for deeper control-flow speculation.
`ifndef RAPT_BRANCH_CHECKPOINTS
`define RAPT_BRANCH_CHECKPOINTS 16
`endif
`ifndef RAPT_BRQ_SIZE
`define RAPT_BRQ_SIZE 8
`endif
`ifndef RAPT_MDQ_SIZE
`define RAPT_MDQ_SIZE 4
`endif

// Conventional cache data-SRAM subarray width in bits. The diagonal L1D
// uses fixed 64-bit chunks; other arrays retain this width limit.
// Presets that do not set it keep the historical 128-bit subarray.
`ifndef RAPT_CACHE_SRAMLEN
`define RAPT_CACHE_SRAMLEN 128
`endif

// Stage widths are independent elaboration choices. Cache lookahead is a
// separate physical capability, not a slot count.
`ifndef RAPT_DECODE_WIDTH
`define RAPT_DECODE_WIDTH 1
`endif
`ifndef RAPT_RENAME_WIDTH
`define RAPT_RENAME_WIDTH `RAPT_DECODE_WIDTH
`endif
`ifndef RAPT_DISPATCH_WIDTH
`define RAPT_DISPATCH_WIDTH `RAPT_RENAME_WIDTH
`endif
`ifndef RAPT_COMMIT_WIDTH
`define RAPT_COMMIT_WIDTH 1
`endif

// Implemented physical-address width, independent of register/data XLEN.
// Cache tags omit bits above this width as well as their index/line offset.
// Keep full request VAs until translation/PMA checks have rejected invalid
// addresses; narrowing a tag must never turn an unmapped address into a hit.
// Sv39 and Sv48 retain their architectural PPN encoding. The platform rejects
// addresses outside the implemented physical range. RV64 permits 32..38 bits
// (default 32), all representable by PC49. The PMA map stays below 4 GiB
// (rtl/configs/memory_map.json). Bare aliases are canonicalized before use.
`ifndef RAPT_PADDR_BITS
`ifdef RAPT_RV64
`define RAPT_PADDR_BITS 32
`else
`define RAPT_PADDR_BITS 32
`endif
`endif

// Implemented pmpaddr width follows the platform PA width (pmpaddr stores
// address bits [PADDR_BITS-1:2]). Unimplemented high CSR bits read as zero.
`ifndef RAPT_PMPADDR_BITS
`ifdef RAPT_RV64
`define RAPT_PMPADDR_BITS (`RAPT_PADDR_BITS - 2)
`else
`define RAPT_PMPADDR_BITS 32
`endif
`endif

// Implemented PC width. RV64 PCs, fetch targets and their predictions are held
// as 49-bit two's-complement values whose sign extension is the architectural
// address: this covers every Sv39/Sv48 virtual address, every implemented
// physical address (PADDR_BITS <= 48) and the all-ones upper-half aliases. Any
// other address is invalid in every translation mode and may be replaced by
// another invalid address before it reaches xepc/xtval (privileged spec WARL
// rule). Define RAPT_PC_FULL_WIDTH to keep XLEN-wide PCs. The H extension also
// keeps XLEN-wide PCs: guest physical addresses (Sv39x4/Sv48x4, up to 50 bits,
// zero-extended) are not sign-extended 49-bit values.
`define RAPT_PC_BITS_OF(xlen) \
  (((xlen) == 64 && `RAPT_PADDR_BITS <= 48 && !`RAPT_PC_FULL_WIDTH_ON) ? 49 : (xlen))
`ifdef RAPT_PC_FULL_WIDTH
`define RAPT_PC_FULL_WIDTH_ON 1
`elsif RAPT_H_EXTENSION
`define RAPT_PC_FULL_WIDTH_ON 1
`else
`define RAPT_PC_FULL_WIDTH_ON 0
`endif
// Convert an XLEN-wide address to a PcW-bit PC. Representable addresses are
// kept exactly. Others keep their low bits and get differing bits PcW-1 and
// PcW-2, so the result stays noncanonical for both Sv39 and Sv48 and
// outside the implemented physical address range.
`define RAPT_PC_LEGALIZE(XW, PW, A) \
  (((PW) == (XW) || &(A[(XW)-1:(PW)-1]) || !(|(A[(XW)-1:(PW)-1]))) ? (PW)'(A) \
      : (PW)'({A[(XW)-1], ~A[(XW)-1], A[(PW)-3:0]}))
// Architectural XLEN-wide value of a PcW-bit PC.
`define RAPT_PC_SEXT(XW, A) (XW)'($signed(A))

// Cache lines are specified in bytes, not XLEN words. A configuration may
// select a smaller line for formal/FPGA capacity, but RV32 and RV64 use the
// same byte line size within that configuration. L1D/L2 derive their
// XLEN-word counts from this value; L1I always uses 32-bit instruction words.
`ifndef RAPT_CACHE_LINE_BYTES
`define RAPT_CACHE_LINE_BYTES 64
`endif

// L2 cache geometry fallbacks for presets that enable RAPT_L2_EN without
// selecting one. Only rapt_pkg::L2LinkConfig and the L2 subsystem read these.
`ifndef RAPT_L2_INCLUSIVE
`define RAPT_L2_INCLUSIVE 1
`endif
// Normal refill contexts, excluding the two reserved scheduler slots.
// Keep the original 64-byte-line budgets unless explicitly overridden.
`ifndef RAPT_L2_NORMAL_MSHRS
`ifdef RAPT_RV64
`define RAPT_L2_NORMAL_MSHRS 5
`else
`define RAPT_L2_NORMAL_MSHRS 3
`endif
`endif
`ifndef RAPT_L2_WBUF_DEPTH
`define RAPT_L2_WBUF_DEPTH 40
`endif
`ifndef RAPT_L2_LEN
`define RAPT_L2_LEN 7
`endif
`ifndef RAPT_L2_LINE_LEN
`define RAPT_L2_LINE_LEN $clog2(`RAPT_CACHE_LINE_BYTES / (`RAPT_XLEN / 8))
`endif
`ifndef RAPT_L2_N_WAYS
`define RAPT_L2_N_WAYS 1
`endif

// Translation-cache sizing. Presets may override these before including this
// file; the fallbacks preserve the original small implementation for external
// configurations that have not selected explicit TLB depths yet.
`ifndef RAPT_ITLB_ENTRIES
`define RAPT_ITLB_ENTRIES 4
`endif
`ifndef RAPT_DTLB_ENTRIES
`define RAPT_DTLB_ENTRIES 4
`endif

// Zero bypasses the shared second-level translation cache.
`ifndef RAPT_L2TLB_ENTRIES
`define RAPT_L2TLB_ENTRIES 0
`endif
`ifndef RAPT_L2TLB_WAYS
`define RAPT_L2TLB_WAYS 1
`endif

// Instruction Set Opcodes
`define RAPT_INST_FENCE_I 32'h0000100f

`define RAPT_OP_LUI___ 7'b0110111
`define RAPT_OP_AUIPC_ 7'b0010111
`define RAPT_OP_JAL___ 7'b1101111
`define RAPT_OP_JALR__ 7'b1100111
`define RAPT_OP_SYSTEM 7'b1110011
`define RAPT_OP_AMO___ 7'b0101111
`define RAPT_OP_FENCE_ 7'b0001111

`define RAPT_OP_C_J___ 7'b0010101
`define RAPT_OP_C_JAL_ 7'b0000101
`define RAPT_OP_C_BEQZ 7'b0011001
`define RAPT_OP_C_BNEZ 7'b0011101

`define RAPT_F3_CSRRW_ 3'b001
`define RAPT_F3_CSRRS_ 3'b010
`define RAPT_F3_CSRRC_ 3'b011

`define RAPT_F3_CSRRWI 3'b101
`define RAPT_F3_CSRRSI 3'b110
`define RAPT_F3_CSRRCI 3'b111
`define RAPT_F3_SYS___ 3'b000
`define RAPT_F3_AMO_W_ 3'b010

// AMO funct5 (inst[31:27]) - distinguishes LR/SC from RMW AMOs.
`define RAPT_F5_AMO_LR 5'b00010
`define RAPT_F5_AMO_SC 5'b00011

// SYSTEM funct7 - used to recognize SFENCE.VMA without funct12 match.
`define RAPT_F7_SFENCE_VMA 7'b0001001

// Whole-instruction encodings for system uops decoded by exact match.
`define RAPT_INST_WFI 32'h10500073

// Page-table entry bits (Sv32 / Sv39 share the low-bit layout).

`define RAPT_CSR_CSW_NONE 3'b000
`define RAPT_CTR_SEL_NONE 4'b0000
`define RAPT_CTR_SEL_CY__ 4'b0001
`define RAPT_CTR_SEL_TM__ 4'b0010
`define RAPT_CTR_SEL_IR__ 4'b0100
`define RAPT_CTR_SEL_HPM3 4'b1000

`define RAPT_OP_R_TYPE_ 7'b0110011
`define RAPT_OP_I_TYPE_ 7'b0010011
`define RAPT_OP_IL_TYPE 7'b0000011
`define RAPT_OP_S_TYPE_ 7'b0100011
`define RAPT_OP_B_TYPE_ 7'b1100011

// RV64 opcodes
`define RAPT_OP_RW_TYPE 7'b0111011
`define RAPT_OP_IW_TYPE 7'b0011011


`define RAPT_ALU_ILL_ 'b01001

`include "rapt_fp_ops.svh"

`define RAPT_ALU_ADD_ 'b00000
`define RAPT_ALU_SUB_ 'b01000
`define RAPT_ALU_EQ__ 'b01100
`define RAPT_ALU_SLT_ 'b00010
`define RAPT_ALU_SLE_ 'b01010
`define RAPT_ALU_SGE_ 'b01110
`define RAPT_ALU_SLTU 'b00011
`define RAPT_ALU_SLEU 'b01011
`define RAPT_ALU_SGEU 'b01111
`define RAPT_ALU_XOR_ 'b00100
`define RAPT_ALU_OR__ 'b00110
`define RAPT_ALU_AND_ 'b00111

`define RAPT_ALU_SLL_ 'b00001
`define RAPT_ALU_SRL_ 'b00101
`define RAPT_ALU_SRA_ 'b01101

// Zba (Address Generation)
`define RAPT_ALU_SH1ADD 'b100000
`define RAPT_ALU_SH2ADD 'b100001
`define RAPT_ALU_SH3ADD 'b100010

// Zbb (Basic Bit-manipulation)
`define RAPT_ALU_ANDN 'b100011
`define RAPT_ALU_ORN_ 'b100100
`define RAPT_ALU_XNOR 'b100101
`define RAPT_ALU_CLZ_ 'b100110
`define RAPT_ALU_CTZ_ 'b100111
`define RAPT_ALU_CPOP 'b101000
`define RAPT_ALU_MAX_ 'b101001
`define RAPT_ALU_MAXU 'b101010
`define RAPT_ALU_MIN_ 'b101011
`define RAPT_ALU_MINU 'b101100
`define RAPT_ALU_SEXTB 'b101101
`define RAPT_ALU_SEXTH 'b101110
`define RAPT_ALU_ZEXTH 'b101111
`define RAPT_ALU_REV8 'b110000
`define RAPT_ALU_ORCB 'b110001
`define RAPT_ALU_ROL_ 'b110010
`define RAPT_ALU_ROR_ 'b110011

// Zbs (Single-bit Operations)
`define RAPT_ALU_BCLR 'b110100
`define RAPT_ALU_BEXT 'b110101
`define RAPT_ALU_BINV 'b110110
`define RAPT_ALU_BSET 'b110111

// Zicond (Conditional Operations)
`define RAPT_ALU_CZERO_EQZ 'b111000
`define RAPT_ALU_CZERO_NEZ 'b111001

// Zbc (Carry-less Multiplication)
`define RAPT_ALU_CLMUL 'b111010
`define RAPT_ALU_CLMULH 'b111011
`define RAPT_ALU_CLMULR 'b111100

// RV64 Zba .UW variants (dedicated opcodes; semantics differ from ADDW/SLLW:
// zero-extend rs1[31:0], produce full 64-bit result, no trunc+sext)
`define RAPT_ALU_ADD_UW 'b111101
`define RAPT_ALU_SLLI_UW 'b111110

// Zkn (Zbkb / Zbkx / Zkne / Zknd / Zknh Scalar Cryptography)
`define RAPT_ALU_ZKN 'b111111

`define RAPT_ALU_MUL___ 'b11000
`define RAPT_ALU_MULH__ 'b11001
`define RAPT_ALU_MULHSU 'b11010
`define RAPT_ALU_MULHU_ 'b11011
`define RAPT_ALU_DIV___ 'b11100
`define RAPT_ALU_DIVU__ 'b11101
`define RAPT_ALU_REM___ 'b11110
`define RAPT_ALU_REMU__ 'b11111

`define RAPT_ALU_LB__ 'b00000
`define RAPT_ALU_LH__ 'b00001
`define RAPT_ALU_LW__ 'b00010
`define RAPT_ALU_LBU_ 'b00100
`define RAPT_ALU_LHU_ 'b00101
`define RAPT_ALU_LWU_ 'b00110
`define RAPT_ALU_LD__ 'b00011

`define RAPT_ALU_SB__ 'b00000
`define RAPT_ALU_SH__ 'b00001
`define RAPT_ALU_SW__ 'b00010
`define RAPT_ALU_SD__ 'b00011

`define RAPT_SB_WSTRB 'b00001
`define RAPT_SH_WSTRB 'b00011
`define RAPT_SW_WSTRB 'b01111
`define RAPT_SD_WSTRB 'b11111

`define RAPT_ATO_LR__ 'b00000
`define RAPT_ATO_SC__ 'b00001
`define RAPT_ATO_SWAP 'b00010
`define RAPT_ATO_ADD_ 'b00011
`define RAPT_ATO_XOR_ 'b00100
`define RAPT_ATO_AND_ 'b00101
`define RAPT_ATO_OR__ 'b00110
`define RAPT_ATO_MIN_ 'b00111
`define RAPT_ATO_MAX_ 'b01000
`define RAPT_ATO_MINU 'b01100
`define RAPT_ATO_MAXU 'b01010


// Privilege Levels
`define RAPT_PRIV_U 2'h0
`define RAPT_PRIV_S 2'h1
`define RAPT_PRIV_M 2'h3

// Supervisor-level CSR
`define RAPT_CSR_FFLAGS 'h001
`define RAPT_CSR_FRM 'h002
`define RAPT_CSR_FCSR 'h003
`define RAPT_CSR_SSTATUS 'h100
`define RAPT_CSR_SIE____ 'h104
`define RAPT_CSR_STVEC__ 'h105

`define RAPT_CSR_SCOUNTE 'h106
`define RAPT_CSR_SENVCFG 'h10a
`define RAPT_CSR_SSTATEEN0 'h10c
`define RAPT_CSR_SSTATEEN3 'h10f

`define RAPT_CSR_SSCRATC 'h140
`define RAPT_CSR_SEPC___ 'h141
`define RAPT_CSR_SCAUSE_ 'h142
`define RAPT_CSR_STVAL__ 'h143
`define RAPT_CSR_SIP____ 'h144
`define RAPT_CSR_STIMECMP 'h14d
`define RAPT_CSR_STIMECMPH 'h15d
`define RAPT_CSR_SATP___ 'h180
`define RAPT_CSR_SCOUNTOVF 'hda0

// Virtual Supervisor & Hypervisor CSRs (H extension)
`define RAPT_CSR_VSSTATUS 'h200
`define RAPT_CSR_VSIE_____ 'h204
`define RAPT_CSR_VSTVEC___ 'h205
`define RAPT_CSR_VSSCRATCH 'h240
`define RAPT_CSR_VSEPC____ 'h241
`define RAPT_CSR_VSCAUSE__ 'h242
`define RAPT_CSR_VSTVAL___ 'h243
`define RAPT_CSR_VSIP_____ 'h244
`define RAPT_CSR_VSTIMECMP 'h24d
`define RAPT_CSR_VSATP____ 'h280

`define RAPT_CSR_HSTATUS 'h600
`define RAPT_CSR_HEDELEG 'h602
`define RAPT_CSR_HIDELEG 'h603
`define RAPT_CSR_HIE____ 'h604
`define RAPT_CSR_HTIMEDELTA 'h605
`define RAPT_CSR_HCOUNTEREN 'h606
`define RAPT_CSR_HGEIE 'h607
`define RAPT_CSR_HENVCFG 'h60a
`define RAPT_CSR_HSTATEEN0 'h60c
`define RAPT_CSR_HSTATEEN1 'h60d
`define RAPT_CSR_HSTATEEN2 'h60e
`define RAPT_CSR_HSTATEEN3 'h60f
`define RAPT_CSR_HTVAL 'h643
`define RAPT_CSR_HIP____ 'h644
`define RAPT_CSR_HVIP___ 'h645
`define RAPT_CSR_HTINST 'h64a
`define RAPT_CSR_HGATP 'h680
`define RAPT_CSR_HGEIP 'he12

// SATP mode bit position: RV32 bit 31, RV64 bit 63
`ifdef RAPT_RV64
`define RAPT_CSR_SATP_MODE_ 63
`define RAPT_CSR_SATP_PPN_W 44
`define RAPT_CSR_SATP_ASID_LSB 44
`else
`define RAPT_CSR_SATP_MODE_ 31
`define RAPT_CSR_SATP_PPN_W 22
`define RAPT_CSR_SATP_ASID_LSB 22
`endif
`define RAPT_CSR_MSTATUS_MPRV 17

// Machine Trap Settup
`define RAPT_CSR_MSTATUS 'h300
`define RAPT_CSR_MISA___ 'h301
`define RAPT_CSR_MEDELEG 'h302
`define RAPT_CSR_MIDELEG 'h303
`define RAPT_CSR_MIE____ 'h304
`define RAPT_CSR_MTVEC__ 'h305
`define RAPT_CSR_MCOUNTE 'h306
`define RAPT_CSR_MENVCFG 'h30a
`define RAPT_CSR_MSTATEEN0 'h30c
`define RAPT_CSR_MSTATEEN3 'h30f

`define RAPT_CSR_MSTATUSH 'h310
`define RAPT_CSR_MENVCFGH 'h31a
`define RAPT_CSR_MSTATEEN0H 'h31c
`define RAPT_CSR_MSTATEEN3H 'h31f
`define RAPT_CSR_MCOUNTINHIBIT 'h320

// Machine Trap Handling
`define RAPT_CSR_MSCRATCH 'h340
`define RAPT_CSR_MEPC___ 'h341
`define RAPT_CSR_MCAUSE_ 'h342
`define RAPT_CSR_MTVAL__ 'h343
`define RAPT_CSR_MIP____ 'h344
`define RAPT_CSR_MTINST 'h34a
`define RAPT_CSR_MTVAL2 'h34b

`define RAPT_CSR_MCYCLE_ 'hb00
`define RAPT_CSR_MINSTRET 'hb02
`define RAPT_CSR_MCYCLEH 'hb80
`define RAPT_CSR_MINSTRETH 'hb82

// Zihpm permits any individual HPM counter to be hardwired read-only zero.
// Raptor exposes the complete architectural CSR ranges in that form.
`define RAPT_CSR_MHPMCOUNTER3 'hb03
`define RAPT_CSR_MHPMCOUNTER31 'hb1f
`define RAPT_CSR_MHPMCOUNTER3H 'hb83
`define RAPT_CSR_MHPMCOUNTER31H 'hb9f
`define RAPT_CSR_MHPMEVENT3 'h323
`define RAPT_CSR_MHPMEVENT31 'h33f
`define RAPT_CSR_MHPMEVENT3H 'h723
`define RAPT_CSR_MHPMEVENT31H 'h73f

`define RAPT_CSR_CYCLE__ 'hc00
`define RAPT_CSR_TIME___ 'hc01
`define RAPT_CSR_INSTRET_ 'hc02

`define RAPT_CSR_CYCLEH_ 'hc80
`define RAPT_CSR_TIMEH__ 'hc81
`define RAPT_CSR_INSTRETH 'hc82
`define RAPT_CSR_HPMCOUNTER3 'hc03
`define RAPT_CSR_HPMCOUNTER31 'hc1f
`define RAPT_CSR_HPMCOUNTER3H 'hc83
`define RAPT_CSR_HPMCOUNTER31H 'hc9f

// Machine Information Registers
`define RAPT_CSR_MVENDORID 'hf11
`define RAPT_CSR_MARCHID__ 'hf12
`define RAPT_CSR_IMPID____ 'hf13
`define RAPT_CSR_MHARTID__ 'hf14
`define RAPT_CSR_MCONFIGPTR 'hf15

// CSR_MSTATUS FLAGS
`define RAPT_CSR_MSTATUS_MPP_ 12:11
`define RAPT_CSR_MSTATUS_SPP_ 8
`define RAPT_CSR_MSTATUS_MPIE 7
`define RAPT_CSR_MSTATUS_SPIE 5
`define RAPT_CSR_MSTATUS_MIE_ 3
`define RAPT_CSR_MSTATUS_SIE_ 1
`define RAPT_CSR_MSTATUS_TVM_ 20
`define RAPT_CSR_MSTATUS_TW__ 21
`define RAPT_CSR_MSTATUS_TSR_ 22
`define RAPT_CSR_MSTATUS_SUM_ 18
`define RAPT_CSR_MSTATUS_MXR_ 19
`define RAPT_CSR_MSTATUS_UBE_ 6
`define RAPT_CSR_MSTATUSH_SBE 4
`define RAPT_CSR_MSTATUSH_MBE 5

// CSR_MCOUNTEREN / SCOUNTEREN bit positions (CY/TM/IR are bits 0/1/2).
`define RAPT_CSR_COUNTEREN_CY 0
`define RAPT_CSR_COUNTEREN_TM 1
`define RAPT_CSR_COUNTEREN_IR 2
// CY/TM/IR are implemented.  HPM counters and their event selectors are
// architecturally present but hardwired zero, so their enable bits are zero.
`define RAPT_CSR_COUNTEREN_WMASK 32'h00000007
// CSR_MCOUNTINHIBIT bit positions (Priv v1.11+: CY=0, TM=1 hardwired 0, IR=2, HPM3=3).
`define RAPT_CSR_MCOUNTINHIBIT_CY 0
`define RAPT_CSR_MCOUNTINHIBIT_IR 2
`define RAPT_CSR_MCOUNTINHIBIT_HPM3 3

// mideleg WARL: only SSI(1)/STI(5)/SEI(9) delegatable.
`define RAPT_CSR_MIDELEG_WMASK 32'h00000222

// sip/sie are restricted views of mip/mie (Priv spec Sec.3.1.9). The S-mode
// visible bits are SSIP/STIP/SEIP (and matching mie). Reads return mip/mie
// masked by SIE_RMASK; writes update the underlying mip/mie bits within
// the writable mask (SSIP only on sip; SSIE/STIE/SEIE on sie).
`define RAPT_CSR_SIE_RMASK 32'h00000222
`define RAPT_CSR_SIE_WMASK 32'h00000222
`define RAPT_CSR_MIE_WMASK 32'h00010AAA
`define RAPT_CSR_SIP_RMASK 32'h00000222
`define RAPT_CSR_SIP_WMASK 32'h00000002
`define RAPT_CSR_MIP_WMASK 32'h00000222

// RVA22/Priv-1.12+ environment controls: FIOM[0], CBIE[5:4], CBCFE[6], and CBZE[7].
`define RAPT_CSR_SENVCFG_WMASK 32'h000000f1
`ifdef RAPT_RV64
`define RAPT_CSR_MENVCFG_STCE 63
`define RAPT_CSR_MENVCFG_WMASK 64'hc000_0000_0000_00f1
`else
`define RAPT_CSR_MENVCFG_WMASK 32'h0000_00f1
`endif

// Internal LSU operation tags used only between decode/IOQ/SQ.  They do not
// escape as AXI byte strobes.
`define RAPT_CBO_ZERO_WALU 5'b10000
`define RAPT_CBO_MGMT_WALU 5'b10001

// tvec MODE field encodings
`define RAPT_TVEC_MODE_DIRECT 2'b00
`define RAPT_TVEC_MODE_VECTORED 2'b01

// CSR_MIE FLAGS
`define RAPT_CSR_MIE_SSIE 1
`define RAPT_CSR_MIE_VSSIE 2
`define RAPT_CSR_MIE_MSIE 3
`define RAPT_CSR_MIE_STIE 5
`define RAPT_CSR_MIE_VSTIE 6
`define RAPT_CSR_MIE_MTIE 7
`define RAPT_CSR_MIE_SEIE 9
`define RAPT_CSR_MIE_VSEIE 10
`define RAPT_CSR_MIE_MEIE 11
`define RAPT_CSR_MIE_LCOFIE 13

// PMP CSR address ranges
`define RAPT_CSR_PMPCFG0 'h3a0
`define RAPT_CSR_PMPCFG1 'h3a1
`define RAPT_CSR_PMPCFG2 'h3a2
`define RAPT_CSR_PMPCFG3 'h3a3
`define RAPT_CSR_PMPADDR0 'h3b0
`define RAPT_CSR_PMPADDR15 'h3bf

// Eight usable PMP entries; retain 16 architectural CSR slots. Slots 8..15
// are WARL read-only zero, without storage or permission comparators.
// PMP grain is a platform choice, independent of XLEN. The default 4 KiB
// grain (G=10) permits page-wide permission reuse. Set log2=2 for legacy G=0.
`ifndef RAPT_PMP_GRANULARITY_LOG2
`define RAPT_PMP_GRANULARITY_LOG2 12
`endif
`define RAPT_PMP_NUM 8
`define RAPT_PMP_CSR_NUM 16
// pmpcfg byte field positions
`define RAPT_PMPCFG_R_ 0
`define RAPT_PMPCFG_W_ 1
`define RAPT_PMPCFG_X_ 2
`define RAPT_PMPCFG_A_ 4:3
`define RAPT_PMPCFG_L_ 7
// pmpcfg A encodings
`define RAPT_PMP_A_OFF 2'd0
`define RAPT_PMP_A_TOR 2'd1
`define RAPT_PMP_A_NA4 2'd2
`define RAPT_PMP_A_NAPOT 2'd3

// Exception Cause Codes (synchronous)
`define RAPT_CAUSE_INSTR_ACC_FAULT 'h1
`define RAPT_CAUSE_ILLEGAL_INST 'h2
`define RAPT_CAUSE_BREAKPOINT 'h3
`define RAPT_CAUSE_LOAD_MISALIGNED 'h4
`define RAPT_CAUSE_LOAD_ACC_FAULT 'h5
`define RAPT_CAUSE_STORE_MISALIGNED 'h6
`define RAPT_CAUSE_STORE_ACC_FAULT 'h7
`define RAPT_CAUSE_ECALL_U 'h8
`define RAPT_CAUSE_ECALL_S 'h9
`define RAPT_CAUSE_ECALL_VS 'ha
`define RAPT_CAUSE_ECALL_M 'hb
`define RAPT_CAUSE_INSTR_PAGE_FAULT 'hc
`define RAPT_CAUSE_LOAD_PAGE_FAULT 'hd
`define RAPT_CAUSE_STORE_PAGE_FAULT 'hf
`define RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT 'h14
`define RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT 'h15
`define RAPT_CAUSE_VIRT_INST 'h16
`define RAPT_CAUSE_STORE_GUEST_PAGE_FAULT 'h17

// Interrupt Cause Codes (bit index, without MSB interrupt flag)
`define RAPT_CAUSE_SSI 'h1
`define RAPT_CAUSE_VSSI 'h2
`define RAPT_CAUSE_MSI 'h3
`define RAPT_CAUSE_STI 'h5
`define RAPT_CAUSE_VSTI 'h6
`define RAPT_CAUSE_MTI 'h7
`define RAPT_CAUSE_SEI 'h9
`define RAPT_CAUSE_VSEI 'ha
`define RAPT_CAUSE_MEI 'hb
`define RAPT_CAUSE_LCOFI 'hd

// CSR Write Masks
// UBE is WARL-zero: every supported privilege mode is little-endian.
// medeleg (WARL): delegable synchronous exceptions only, matching the Spike
// reference for this extension set (RV32IMAC+S, Zicntr, no Zicfiss/Zicfilp/H):
//   bits 1-9   fetch-access/illegal/breakpoint/misaligned-LS/LS-access/ecall-U/S
//   bits 12/13/15  page faults
//   bit  19    hardware-error fault (Zicntr)
// Hardwired 0: bit 0 (misaligned fetch; C ext), bit 11 (ecall-M, per spec),
// bit 18 (software check; needs Zicfiss/Zicfilp), reserved/hypervisor bits.
// Bit 18 leak caused a Spike-difftest ABORT on the OpenSBI medeleg write.
`define RAPT_CSR_MEDELEG_WMASK 'h8b3fe
// XS is read-only zero: no additional user extension has architectural state.
`define RAPT_CSR_MSTATUS_WMASK 32'h007E79AA
`define RAPT_CSR_SSTATUS_WMASK 32'h000C6122

// Hardwired mstatus/sstatus bits per RISC-V Priv Sec.3.1.6: in RV64 the SXL/UXL
// fields are WARL but our implementation only supports XLEN=64 in S/U modes,
// so they are tied to MXL=2. mstatus.SXL[35:34]=2 and mstatus.UXL[33:32]=2
// (=> 64'h0000_000A_0000_0000); sstatus only exposes UXL (=> 64'h0000_0002_0000_0000).
// In RV32 these fields don't exist so the constants are zero.
`ifdef RAPT_RV64
`define RAPT_CSR_MSTATUS_SD 64'h8000_0000_0000_0000
`define RAPT_CSR_SSTATUS_CMASK 64'h8000_0000_000C_6122
`define RAPT_CSR_MSTATUS_HW 64'h0000_000A_0000_0000
`define RAPT_CSR_SSTATUS_HW 64'h0000_0002_0000_0000
`else
`define RAPT_CSR_MSTATUS_SD 32'h80000000
`define RAPT_CSR_SSTATUS_CMASK 32'h800C6122
`define RAPT_CSR_MSTATUS_HW 32'h0
`define RAPT_CSR_SSTATUS_HW 32'h0
`endif

// Raptor platform posted-write error diagnostics. Not a standard ISA extension.
`define RAPT_CSR_MBERR_STATUS 12'h7c0
`define RAPT_CSR_MBERR_ADDR 12'hfc0
`define RAPT_BUS_ERROR_IRQ 16

`endif
