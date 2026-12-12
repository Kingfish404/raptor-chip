`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

// Re-Order Unit (ROU) - dispatch queue + reorder buffer + commit.
//
// Sub-sections:
//   1. Rename skid            - holds a registered group for ROB allocation
//   2. ROB Dispatch Buffer    - independently steers allocated owners to domains
//   3. Reorder Buffer (ROB)   - tracks in-flight instructions for in-order commit
//   4. Operand Bypass         - forwards results while work awaits a domain
//   5. Commit Logic           - retires ROB head when ready
//
// Rename input, dispatch allocation and retirement widths are independent.
module rapt_rou #(
    parameter rapt_pkg::core_config_t Cfg = rapt_pkg::CoreConfig,
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter int unsigned NumSlots = Cfg.dispatch_width,
    parameter int unsigned ScanEntries = Cfg.steer_scan_entries,
    parameter int unsigned SteerCandidates = ScanEntries,
    parameter int unsigned RenameWidth = Cfg.rename_width,
    parameter int unsigned CommitWidth = Cfg.commit_width,
    parameter type UopT = rapt_pkg::uop_t,
    parameter int unsigned NumCompletions = Cfg.completion_ports,
    parameter int unsigned NumDependencies = Cfg.completion_dependencies,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter unsigned IIQ_SIZE = Cfg.dispatch_entries,
    parameter unsigned ROB_SIZE = Cfg.rob_entries,
    parameter unsigned OperandSpillEntries = Cfg.operand_spill_entries,
    /* verilator lint_off UNUSEDPARAM */
    parameter unsigned RNUM = Cfg.arch_regs,
    parameter unsigned RLEN = rapt_pkg::index_bits(Cfg.arch_regs),
    /* verilator lint_on UNUSEDPARAM */
    parameter unsigned PLEN = rapt_pkg::index_bits(Cfg.phys_regs),
    parameter unsigned GenerationBits = Cfg.rob_generation_bits,
    parameter unsigned CheckpointEntries = Cfg.branch_checkpoints,
    parameter unsigned CheckpointBits = rapt_pkg::index_bits(CheckpointEntries),
    parameter unsigned XLEN = Cfg.xlen,
    // The integrated core supplies the accepted completion fabric. Standalone
    // hostile-input harnesses may enable the local guard without making the
    // production datapath pay for the same ROB lookup twice.
    parameter bit ValidateCompletionInputs = 1'b0,
    // Composition may deliver accepted operand data before ROB completion.
    parameter bit SeparateOperandWake = 1'b0,
    // Enable only when writeback_done is the held completion of a drain that
    // already observed SQ, memory and writeback quiescence for this ROB owner.
    parameter bit RegisteredDrainCompletion = 1'b0,
    parameter bit CompactFpOperands = 1'b0,
    // Read immutable instruction fields before the registered dispatch window.
    // Allocations enter the carry lanes on the following cycle.
    parameter bit RegisteredDispatchPayload = 1'b0,
    // Completion ports that can write an FPR. The core passes its memory and
    // FEU ports so the FP result file and resolve bypass ignore the others.
    parameter logic [31:0] FpWritePorts = '1,
    // The core serializes vector moves at the head, so they can use the FEU data bank.
    parameter bit ShareVectorFpPort = 1'b0,
    // Zero-tag operands arrive as rapt_pkg::derive_op* selectors.
    parameter bit DerivedConstants = 1'b0,
    // Omit 64-bit operand spill storage and dispatch-lane PRF value muxes
    // when all execution units read the physical register file post-issue.
    parameter bit TagOnlyDispatch = 1'b0,
    // Bypass the local rename skid buffer when upstream rename_pipe already
    // supplies a registered, prefix-packed stream of equal width.
    parameter bit DirectRenameInput = 1'b0,
    // Eliminate the intermediate ROB_DP dispatch window and operand spill
    // table: admit rename lanes directly into ROB_EX and execution queues.
    parameter bit DirectDispatch = 1'b0,
    // Feed the validated live branch-pipe completion directly into
    // recovery_pending so redirect_valid pulses one cycle earlier.
    parameter bit EarlyBranchRecovery = 1'b0,
    // Rewind rob_tail and squash younger ROB/LSU entries immediately once
    // rename checkpoints are restored and LSU has no younger in-flight ops.
    parameter bit FastBranchRewind = 1'b0
) (
`ifdef RAPT_V_EXTENSION
    input logic [4:0] fp_scalar_rs1_addr,
    output logic [63:0] fp_scalar_rs1_data,
`endif
    input rapt_pkg::fp_sources_t fp_read_source,
    output logic [2:0][63:0] operand_read_value,
    output logic [2:0] fp_read_ready,
    output rapt_pkg::fp_sources_t fp_dispatch_source[NumSlots],
    input CompletionT completion[NumCompletions],
    input CompletionT operand_wake[NumCompletions],
    /* verilator lint_off UNUSEDSIGNAL */
    input CompletionT early_branch,
    input logic checkpoint_restore_hit_i,
    input logic lsu_younger_busy_i,
    /* verilator lint_on UNUSEDSIGNAL */
    rob_completion_owner_if.owner completion_owner,
    input clock,
    input logic writeback_done,
    output logic writeback_drain,
    output logic writeback_clean,
    output logic writeback_cbo,
    output logic writeback_cbo_invalidate,
    output logic [XLEN-1:6] writeback_block,
    output logic rename_buffer_empty_o,

    rnu_rou_if.slave rnu_rou,
    rapt_recovery_if.source recovery,
    checkpoint_release_if.source checkpoint_release,

    exu_prf_if.master exu_prf,
    output SlotT dispatch[NumSlots],
    output rapt_pkg::execution_domain_t candidate_domain[SteerCandidates],
    output logic candidate_valid[SteerCandidates],
    input logic candidate_ready[SteerCandidates],
    input logic selected_valid[NumSlots],
    input logic [rapt_pkg::index_bits(SteerCandidates)-1:0] selected_candidate[NumSlots],

    // interrupt
    csr_bcast_if.in csr_bcast,
    // Async trap inputs: timer, software, external, and S-level sources
    input clint_timer_trap,
    input clint_sw_trap,
    input clint_ext_trap,

    // S-level (SEI/SSI/STI) interrupt (level), already routed to its M or S
    // target and prioritized by csr; ranked below bus-error/MEI/MSI/MTI here.
    input                  s_int_pending,
    input [`RAPT_XLEN-1:0] s_int_cause,

    // commit
    rou_cmu_if.out rou_cmu,
    rou_csr_if.out rou_csr,
    rou_lsu_if.out rou_lsu,

    // RISC-V Debug: external halt request from the cluster Debug Module.
    // When asserted (level), block UOQ->ROB dispatch so the in-flight ROB
    // drains naturally; once `rob_empty` we report `halted_o` to the DM.
    // The debug interface applies the resume PC before the DM releases halt.
    input  logic                                           dm_haltreq_i,
    rapt_debug_if.hart                              debug,
    output logic                                           halted_o,
    // Next architectural PC at the halt boundary (= npc of the youngest
    // committed instruction, or PC_RESET on cold halt). The DM samples
    // this on the halted_o rising edge and uses it as dpc.
    output logic              [`RAPT_PC_BITS_OF(XLEN)-1:0] halt_pc_o,
    // Progress pulse for ordinary retirement and synchronous trap delivery.
    output logic                                           commit_fire_o,

    // A2: PMU: one-cycle pulse when ROB becomes full
    /* verilator lint_off UNUSEDSIGNAL */
    output logic pmu_rob_full,
    /* verilator lint_on UNUSEDSIGNAL */
`ifdef RAPT_H_EXTENSION
    input logic [XLEN-1:2] ifetch_gpf_gpa_i,
    input logic ifetch_gpf_ptw_i,
`endif

    input reset
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  // The CSR vector is XLEN-wide WARL state; fetch uses its PC representation.
  wire [PcW-1:0] trap_vector = `RAPT_PC_LEGALIZE(XLEN, PcW, csr_bcast.tvec);

  localparam logic [NumCompletions-1:0] ControlFlowPorts =
      NumCompletions'(rapt_pkg::completion_control_flow_mask(
      Cfg
  ));
  localparam int RBits = rapt_pkg::index_bits(ROB_SIZE);
  localparam int QBits = rapt_pkg::index_bits(IIQ_SIZE);
  localparam int SlotBits = rapt_pkg::index_bits(NumSlots);
  localparam int SpillBits = rapt_pkg::index_bits(OperandSpillEntries);
  localparam int NumDomains = Cfg.execution_domains;
  localparam int RetireBits = rapt_pkg::index_bits(rapt_pkg::CommitWidth + 1);
  localparam int unsigned ActiveSteerCandidates = ScanEntries - NumSlots;
  localparam int unsigned ActiveCandidateBits = rapt_pkg::index_bits(ActiveSteerCandidates);
  logic [RBits-1:0] rob_head, rob_tail, h0;
  logic [RBits-1:0] rob_alloc[NumSlots], commit_index[CommitWidth];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [RBits-1:0] dispatch_index[ScanEntries];
  logic dispatch_from_allocation[ScanEntries];
  logic [SlotBits-1:0] dispatch_source_slot[ScanEntries];
  /* verilator lint_on UNUSEDSIGNAL */
  rapt_pkg::rob_entry_t rob_entry[ROB_SIZE];
  typedef struct packed {
    rapt_pkg::rob_state_t state;
    logic trap, wen, control_flow, ras_op, serializing, mispredict, bpu_mispredict;
    logic atomic, drains_sq;
    logic fence_time, cbo, cbo_inval, fence_i_kind;
`ifndef SYNTHESIS
    logic difftest_skip;
`endif
  } retire_flags_t;
  retire_flags_t registered_flags[ROB_SIZE];
  retire_flags_t next_head[CommitWidth];
`ifdef RAPT_SVA_ACTIVE
  retire_flags_t reference_next[ROB_SIZE];
`endif
  logic [RBits-1:0] rob_head_next;
  logic [CommitWidth-1:0] head_wb_q;
  logic [CommitWidth-1:0] head_trap_q;
  logic [CommitWidth-1:0] head_wen_q;
  logic [CommitWidth-1:0] head_control_flow_q;
  logic [CommitWidth-1:0] head_ras_op_q;
  logic [CommitWidth-1:0] head_mispredict_q;
  logic [CommitWidth-1:0] head_bpu_mispredict_q;
  logic [CommitWidth-1:0] head_drains_sq_q;
  logic [CommitWidth-1:0] head_special_non_trap_q;
  logic head_atomic_q;
  logic head_drain_q;
  logic head_fence_time_q;
  logic head_cbo_q;
  logic head_cbo_inval_q;
  logic head_fence_i_kind_q;
  // Project narrow, dynamically indexed state out of the packed ROB record
  // before selecting it.  Some FPGA synthesis flows otherwise build a mux
  // for the entire rob_entry_t and discard every bit except `trap` afterward.
  logic [ROB_SIZE-1:0] rob_trap;
  for (genvar entry = 0; entry < ROB_SIZE; entry++) begin : g_rob_trap_view
    assign rob_trap[entry] = rob_entry[entry].trap;
  end
`ifdef RAPT_RVFI
  // Optional per-owner trace, separate from functional retirement metadata.
  logic [XLEN-1:0] rvfi_mem_addr[ROB_SIZE], rvfi_mem_data[ROB_SIZE], rvfi_mem_result[ROB_SIZE];
`endif
  // The complete uop lives only while its owner waits for execution dispatch
  // in the 16-entry spill. ROB retirement needs a much narrower, immutable
  // summary; storing the full execution payload in every ROB slot duplicates
  // the spill and makes the dispatch read a 32:1 wide mux.
  typedef struct packed {rapt_pkg::execution_domain_t domain;} retire_schedule_t;
  typedef struct packed {logic atomic_sc;} retire_int_t;
  typedef struct packed {
    logic conditional;
    logic jump;
    logic indirect;
    rapt_pkg::tage_meta_t tage_meta;
    rapt_pkg::ras_action_t ras;
  } retire_branch_t;
  typedef struct packed {
    logic valid;
    logic ecall;
    logic ebreak;
    logic fence_i;
    logic fence;
    logic mret;
    logic sret;
    rapt_pkg::system_kind_t kind;
  } retire_sys_t;
  typedef struct packed {
    retire_int_t int_op;
    retire_branch_t branch;
    retire_sys_t sys;
  } retire_execute_t;
  typedef struct packed {
    retire_schedule_t schedule;
    retire_execute_t execute;
`ifdef RAPT_V_EXTENSION
    logic vset;
`endif
    logic fetch_csr_change;
    logic c;
`ifdef RAPT_UOP_HAS_INST
    logic [31:0] inst;
`endif
`ifdef RAPT_RVFI
    logic [31:0] rvfi_inst;
`endif
    // Retired PCs are instruction addresses and therefore have bit 0 clear.
    logic [PcW-1:1] pc;
  } retire_uop_t;
  retire_uop_t uop_pl[ROB_SIZE];
  localparam int RetireDataBits = $bits(retire_uop_t) - $bits(retire_schedule_t);
  typedef logic [RetireDataBits-1:0] retire_data_t;
  retire_schedule_t retire_schedule[ROB_SIZE];
  retire_data_t retire_data[ROB_SIZE];
  retire_uop_t commit_uop[CommitWidth+1];
  // These retirement views each consume only their relevant fields.
  /* verilator lint_off UNUSEDSIGNAL */
  retire_uop_t youngest_uop, branch_uop, prior_branch_uop, store_uop;
  /* verilator lint_on UNUSEDSIGNAL */
  localparam int CommitSlotBits = rapt_pkg::index_bits(CommitWidth);
  localparam int CommitReadBits = rapt_pkg::index_bits(CommitWidth + 1);
  logic [CommitSlotBits-1:0] branch_commit_slot, prior_branch_commit_slot, store_commit_slot;
  logic [RBits-1:0] retire_read_index[CommitWidth+1];
  retire_data_t retire_read_data[CommitWidth+1];
  logic [ROB_SIZE-1:0] rob_entry_busy;
`ifdef RAPT_SVA_ACTIVE
  logic [11:0] retire_imm_shadow[ROB_SIZE];
`endif
  // Distinct allocation lanes write distinct banks. A commit group plus its
  // lookahead can then read every word from the head row and the next row.
  localparam int RetireBankWidth = NumSlots > CommitWidth ? NumSlots : CommitWidth;
  localparam int RetireBanks = 1 << $clog2(RetireBankWidth);
  localparam bit BankRetireData = ROB_SIZE % RetireBanks == 0;
`ifdef SYNTHESIS
  localparam bit RetireShadow = !BankRetireData;
`else
  localparam bit RetireShadow = 1'b1;
`endif
  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_retire_view
    assign uop_pl[e] = {retire_schedule[e], retire_data[e]};
  end
  for (genvar c = 0; c <= CommitWidth; c++) begin : g_retire_read
    assign retire_read_index[c] = RBits'((int'(rob_head) + c) % ROB_SIZE);
    assign commit_uop[c] = {retire_schedule[retire_read_index[c]], retire_read_data[c]};
    if (!BankRetireData) begin : g_flop_data
      assign retire_read_data[c] = retire_data[retire_read_index[c]];
    end
`ifdef RAPT_SVA_ACTIVE
    wire retire_payload_matches = commit_uop[c] == uop_pl[retire_read_index[c]];
    `RAPT_SVA_IMPLY(clock, reset, ROB_RETIRE_PAYLOAD_EQUIVALENT,
                    rob_entry_busy[retire_read_index[c]], retire_payload_matches)
    wire csr_context_matches = commit_uop[c].fetch_csr_change == fetch_csr_changes(
        retire_imm_shadow[retire_read_index[c]]
    );
    `RAPT_SVA_IMPLY(clock, reset, ROB_RETIRE_CSR_CONTEXT, rob_entry_busy[retire_read_index[c]],
                    csr_context_matches)
`endif
  end
  // CSR addresses and selective-fence selectors belong to the one serialized
  // system owner, like csr_wdata_q. Illegal-instruction tval is stored separately.
  logic [11:0] serial_imm;
  logic serial_keep_fetch_q;
  // One registered rename group absorbs allocation backpressure. The final
  // allocation can replace it with the next group on the same edge.
  localparam int SkidIndexBits = rapt_pkg::index_bits(RenameWidth);
  localparam int SkidCountBits = rapt_pkg::index_bits(RenameWidth + 1);
  logic [SkidCountBits-1:0] skid_count, skid_start;
  logic [SkidCountBits-1:0] skid_count_next;
  // Registered prefix validity keeps count decoding off the allocation edge.
  logic [RenameWidth-1:0] skid_valid;
  wire skid_empty = DirectRenameInput ? !rnu_rou.valid[0] : !skid_valid[0];
  assign rename_buffer_empty_o = skid_empty;
`ifndef SYNTHESIS
  // Preserve the simulator's stall-dump names without retaining ring storage.
  /* verilator lint_off UNUSEDSIGNAL */
  wire [QBits-1:0] uoq_head = QBits'(int'(skid_start) + int'(skid_count));
  wire [QBits-1:0] uoq_tail = QBits'(skid_start);
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  typedef logic [PcW-1:0] rename_pc_t;
  typedef logic [XLEN-1:0] rename_word_t;
  typedef logic [PLEN-1:0] rename_phys_t;
  `RAPT_RENAME_SLOT_TYPE(RenameSlotT, UopT, rename_pc_t, rename_word_t, rename_phys_t)
  RenameSlotT skid_slot[RenameWidth];
  logic skid_checkpoint_valid[RenameWidth];
  logic [CheckpointBits-1:0] skid_checkpoint[RenameWidth];
  logic [QBits-1:0] deq_index[NumSlots];
  logic [IIQ_SIZE-1:0] uoq_valid;
  UopT uoq_uops[IIQ_SIZE];
  logic [PLEN-1:0] uoq_pr1[IIQ_SIZE], uoq_pr2[IIQ_SIZE], uoq_prd[IIQ_SIZE], uoq_prs[IIQ_SIZE];
  logic uoq_checkpoint_valid[IIQ_SIZE];
  logic [CheckpointBits-1:0] uoq_checkpoint[IIQ_SIZE];
  // One immutable value slot per source: rename supplies it for a zero tag
  // (immediate, PC or x0). Register sources keep only their tag; the PRF and
  // the accepted wake are read once, on the dispatch lane.
  logic [XLEN-1:0] uoq_op1[IIQ_SIZE], uoq_op2[IIQ_SIZE];
  logic enq_fire[RenameWidth], deq_fire[NumSlots], commit_fire[CommitWidth];
  /* verilator lint_off UNUSEDSIGNAL */
  logic endpoint_fire[ScanEntries];
  int unsigned endpoint_count;
  /* verilator lint_on UNUSEDSIGNAL */
  int unsigned enqueue_count, dispatch_count, commit_count;
  assign youngest_uop = commit_uop[commit_count!=0?commit_count-1 : 0];
  assign branch_uop = commit_uop[CommitReadBits'(branch_commit_slot)];
  assign prior_branch_uop = commit_uop[CommitReadBits'(prior_branch_commit_slot)];
  assign store_uop = commit_uop[CommitReadBits'(store_commit_slot)];
  logic [RenameWidth-1:0] skid_remaining;
  for (genvar s = 0; s < RenameWidth; s++) begin : g_skid_remaining
    if (s < NumSlots) assign skid_remaining[s] = skid_valid[s] && !deq_fire[s];
    else assign skid_remaining[s] = skid_valid[s];
  end
  wire skid_replace = !(|skid_remaining);
  if (!DirectRenameInput) begin : g_skid_replace_contract
    `RAPT_SVA(clock, reset, ROU_SKID_REPLACE, skid_replace == (dispatch_count == int'(skid_count)))
  end
  logic admission_present[NumSlots], admission_rob_available[NumSlots], admission_serial[NumSlots];
  logic admission_eligible[NumSlots], allocation_endpoint_ready[NumSlots];
  /* verilator lint_off UNUSEDSIGNAL */
  rapt_pkg::dispatch_stop_t dispatch_stop;
  int unsigned steer_candidate_count, steer_bypass_count;
  logic steer_oldest_blocked;
  /* verilator lint_on UNUSEDSIGNAL */
`ifndef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  rapt_pkg::dispatch_stop_t pmu_dispatch_reason;
  logic [31:0] pmu_dispatch_count, pmu_dispatch_stop_domain;
  logic [31:0] pmu_steer_candidates, pmu_steer_accepted, pmu_steer_bypass;
  logic [31:0] pmu_steer_pending, pmu_steer_blocked_domain;
  logic [31:0] steer_pending_domain[NumDomains];
  logic [31:0] pmu_steer_pending_domain[NumDomains]  /* verilator public_flat_rd */;
  logic pmu_steer_oldest_blocked;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  logic serialize_in_flight, head0_valid, head0_flush;
  logic rob_empty  /* verilator public_flat_rd */;
  logic flush_pipe, flush_apply, fetch_context_stable, recieved_trap;
  logic recieved_sw_trap  /* verilator public */;
  logic [XLEN-1:0] trap_cause  /* verilator public */;
  logic [PcW-1:0] trap_pc, commit_npc_q, flush_target_r;
  logic [PcW-1:0] youngest_npc, xret_npc_q;
  logic [ PcW-1:0] commit_npc  [CommitWidth];
  // CSR/system operations enter only an empty ROB and block younger allocation.
  // Thus at most one CSR write payload can be live; keep it once, not per ROB
  // entry. The per-entry csr_wen bit still owns commit and trap cancellation.
  logic [XLEN-1:0] csr_wdata_q;
  // Like BOOM's oldest-exception record, only the earliest live synchronous
  // trap can reach architectural commit. A trap bit remains in each entry;
  // its full-width cause has one owner-selected copy instead of ROB_SIZE copies.
  logic oldest_exception_valid, exception_next_valid;
  logic [RBits-1:0] oldest_exception_owner, exception_next_owner;
  logic [5:0] oldest_exception_cause, exception_next_cause;
  logic [XLEN-1:0] oldest_exception_tval, exception_next_tval;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] oldest_exception_gpaddr, exception_next_gpaddr;
  logic oldest_exception_gptw, exception_next_gptw;
  logic oldest_exception_explicit_guest, exception_next_explicit_guest;
  function automatic logic is_hmem_trap_cause(input logic [5:0] c);
    return c == 6'(`RAPT_CAUSE_LOAD_MISALIGNED) || c == 6'(`RAPT_CAUSE_LOAD_ACC_FAULT)
        || c == 6'(`RAPT_CAUSE_STORE_MISALIGNED) || c == 6'(`RAPT_CAUSE_STORE_ACC_FAULT)
        || c == 6'(`RAPT_CAUSE_LOAD_PAGE_FAULT) || c == 6'(`RAPT_CAUSE_STORE_PAGE_FAULT)
        || c == 6'(`RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT)
        || c == 6'(`RAPT_CAUSE_STORE_GUEST_PAGE_FAULT);
  endfunction
`endif
  // CBO is serializing and has one live owner. Retain its translated physical
  // block address for the inclusive L2 directory.
  logic [XLEN-1:6] cbo_block_q;
  logic head_cbo, head_cbo_inval;
`ifndef SYNTHESIS
  // Diagnostic-only copy for the SQ commit-address contract. The SQ owns the
  // functional address; this witness is not needed in synthesized hardware.
  logic [XLEN-1:0] store_addr_witness[ROB_SIZE];
`endif
  logic async_trap_pending;
  logic [XLEN-1:0] async_trap_cause;
  logic [ROB_SIZE-1:0] rob_entry_executing;
  logic rob_control_flow[ROB_SIZE];
  logic rob_ras_op[ROB_SIZE];
  logic rob_conditional[ROB_SIZE];
  // Compact retirement controls are decoded once at allocation, before the
  // wide ROB uop read and the commit-prefix chain.
  logic rob_serializing[ROB_SIZE];
  logic rob_drains_sq[ROB_SIZE];
  logic rob_fence_time[ROB_SIZE];
  logic rob_cbo[ROB_SIZE];
  logic rob_cbo_inval[ROB_SIZE];
  logic rob_fence_i_kind[ROB_SIZE];
  logic rob_atomic[ROB_SIZE];
`ifdef RAPT_V_EXTENSION
  logic [ROB_SIZE-1:0] rob_vector_mem;
`endif
  logic [ROB_SIZE-1:0] rob_vector_mem_live;
  logic [ROB_SIZE-1:0] rob_dispatch_pending, rob_dispatch_eligible;
  logic [SpillBits-1:0] rob_dp_spill[ROB_SIZE];
  logic [GenerationBits-1:0] rob_next_generation[ROB_SIZE];
  logic [GenerationBits-1:0] rob_owner_generation[ROB_SIZE];
  logic rob_checkpoint_valid[ROB_SIZE];
  logic [CheckpointBits-1:0] rob_checkpoint[ROB_SIZE];
  logic [ROB_SIZE-1:0] rob_bpu_mispredict;
  logic [ROB_SIZE-1:0] rob_younger;
  logic fast_rewind_fire;
  // A checkpoint is live only until its control-flow instruction resolves.
  // Keep predicted targets in this small shared file instead of the UOQ and
  // execution-domain queues. The ROB entry carries only the checkpoint ID.
  typedef logic [PcW-1:0] prediction_t;
  localparam int BranchPortIdx   = rapt_pkg::completion_branch_port(Cfg);
  localparam int PredictionReads = NumCompletions + NumSlots + int'(EarlyBranchRecovery);
  logic [CheckpointBits-1:0] prediction_index[PredictionReads];
  prediction_t prediction[PredictionReads];
  logic completion_mispredict[NumCompletions];
  logic [PLEN-1:0] rob_owner_prd[ROB_SIZE];
  logic [RLEN-1:0] rob_owner_rd[ROB_SIZE];
  logic completion_valid[NumCompletions];
  logic completion_identity_match[NumCompletions];
  logic completion_payload_match[NumCompletions];
  logic rob_full_r;
  logic recovery_pending;
  logic [RBits-1:0] recovery_owner;
  logic [PcW-1:0] recovery_target;
  logic recovery_taken;
  logic [PcW:0] recovery_payload;
  logic [GenerationBits-1:0] recovery_generation;
  logic recovery_owner_current;
  logic recovery_announced;
  logic [RBits-1:0] recovery_announced_owner;
  logic [PcW-1:0] recovery_announced_target;
  logic [GenerationBits-1:0] recovery_announced_generation;
  logic recovery_candidate_valid[NumCompletions];
  logic [RBits-1:0] recovery_candidate_index[NumCompletions];
  logic [GenerationBits-1:0] recovery_candidate_generation[NumCompletions];
  logic [PcW:0] recovery_candidate_payload[NumCompletions];
  logic pmu_enqueue_ready;
  assign pmu_enqueue_ready = rnu_rou.ready[0];
  localparam int StoreMarks  = CommitWidth >= 4 ? 2 : 1;
  localparam int BranchMarks = CommitWidth >= 4 ? 2 : 1;
  logic [RBits-1:0] youngest_commit, store_commit, second_store_commit, branch_commit;
  logic second_store_valid, prior_branch_commit_valid;
  logic store_commit_valid, branch_commit_valid, commit_branch_mispredict;
  localparam int NWB = NumCompletions;
  localparam int SpillXlen = TagOnlyDispatch ? 2 : XLEN;
  logic wb_valid_v[NWB];
  wire spill_completion_valid[NWB];
  logic [PLEN-1:0] wb_prd_v[NWB];
  logic [XLEN-1:0] wb_res_v[NWB];
  logic [SpillXlen-1:0] spill_wb_res[NWB];
  logic spill_allocate_valid[NumSlots], spill_allocate_ready[NumSlots];
  logic [SpillXlen-1:0] spill_allocate_op1[NumSlots], spill_allocate_op2[NumSlots];
  logic [PLEN-1:0] spill_allocate_pr1[NumSlots], spill_allocate_pr2[NumSlots];
  localparam int WindowResident = ScanEntries - 2 * NumSlots;
  localparam int ValueReadPorts = NumSlots + (RegisteredDispatchPayload ? WindowResident : 0);
  UopT spill_allocate_uop[NumSlots], spill_read_uop[ValueReadPorts];
  logic [SpillBits-1:0] spill_allocate_index[NumSlots];
  /* verilator lint_off UNUSEDSIGNAL */
  logic spill_release_valid[NumSlots];
  logic [SpillBits-1:0] spill_release_index[NumSlots];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SpillBits-1:0] spill_read_index[ValueReadPorts];
  logic spill_read_valid[ValueReadPorts];
  logic [SpillXlen-1:0] spill_read_op1[ValueReadPorts], spill_read_op2[ValueReadPorts];
  logic [PLEN-1:0] spill_read_pr1[ValueReadPorts], spill_read_pr2[ValueReadPorts];
  for (genvar p = 0; p < NWB; p++) begin : g_wb_capture
    assign spill_completion_valid[p] = 1'b0;
    assign spill_wb_res[p] = SpillXlen'(wb_res_v[p]);
    if (SeparateOperandWake) begin : g_operand
      // Every operand holder observes the same accepted event, including
      // values bypassed into execution queues on their allocation edge.
      assign wb_valid_v[p] = operand_wake[p].valid && operand_wake[p].rd != 0;
      assign wb_prd_v[p]   = operand_wake[p].prd;
      assign wb_res_v[p]   = operand_wake[p].result;
    end else begin : g_completion
      assign wb_valid_v[p] = completion_valid[p] && completion[p].rd != 0;
      assign wb_prd_v[p]   = completion[p].prd;
      assign wb_res_v[p]   = completion[p].result;
    end
  end
  if (!DirectDispatch) begin : g_operand_spill
    rapt_operand_value_spill #(
        .Xlen(SpillXlen),
        .UopT(UopT),
        .PhysBits(PLEN),
        .SpillEntries(OperandSpillEntries),
        .AllocateWidth(NumSlots),
        .ReleaseWidth(NumSlots),
        .ReadPorts(ValueReadPorts),
        .CompletionPorts(NWB),
        .SpillBits(SpillBits),
        .ResolveAtDispatch(1'b1)
    ) operand_values (
        .clock,
        .reset,
        .flush(flush_pipe),
        .allocate_valid(spill_allocate_valid),
        .allocate_uop(spill_allocate_uop),
        .allocate_op1(spill_allocate_op1),
        .allocate_op2(spill_allocate_op2),
        .allocate_pr1(spill_allocate_pr1),
        .allocate_pr2(spill_allocate_pr2),
        .allocate_ready(spill_allocate_ready),
        .allocate_index(spill_allocate_index),
        .release_valid(spill_release_valid),
        .release_index(spill_release_index),
        .read_index(spill_read_index),
        .read_valid(spill_read_valid),
        .read_uop(spill_read_uop),
        .read_op1(spill_read_op1),
        .read_op2(spill_read_op2),
        .read_pr1(spill_read_pr1),
        .read_pr2(spill_read_pr2),
        // Spilled operands are immutable; register sources resolve at dispatch.
        .completion_valid(spill_completion_valid),
        .completion_prd(wb_prd_v),
        .completion_result(spill_wb_res)
    );
  end else begin : g_no_operand_spill
    for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_tie
      assign spill_allocate_ready[s] = 1'b1;
      assign spill_allocate_index[s] = '0;
    end
    for (genvar r = 0; r < ValueReadPorts; r++) begin : g_read_tie
      assign spill_read_valid[r] = 1'b0;
      assign spill_read_uop[r] = '0;
      assign spill_read_op1[r] = '0;
      assign spill_read_op2[r] = '0;
      assign spill_read_pr1[r] = '0;
      assign spill_read_pr2[r] = '0;
    end
  end
  assign h0 = rob_head;
  always_ff @(posedge clock)
    rob_empty <= reset || flush_pipe || next_head[0].state == rapt_pkg::ROB_CM;
  `RAPT_SVA(clock, reset, ROB_EMPTY_MATCHES_WINDOW, rob_empty == !(|rob_entry_busy))
  // UOQ entries can already contain PRF operand snapshots when admission
  // stops. Discard all speculative state at the drained boundary before a
  // debugger may modify architectural registers; resume refetches that PC.
  logic debug_halt_flushed, debug_halt_flush;
  logic debug_stop_q, debug_step_issued_q, debug_resume_q;
  logic [2:0] debug_cause_q;
  logic debug_halt, debug_resume_flush, debug_ebreak, debug_ebreak_enabled;
  logic debug_drain_req;
  assign debug_halt = dm_haltreq_i || debug_stop_q;
  assign debug_resume_flush = debug.enable && debug.resume_valid && halted_o && !debug_resume_q;
  assign debug.resume_ack = debug_resume_q;
  assign debug.prv = csr_bcast.priv;
  assign debug.fetch_block = debug.enable && (debug_stop_q || debug_step_issued_q);
  assign debug.cause = debug_stop_q ? debug_cause_q : 3'd3;
  assign debug_ebreak_enabled = debug.enable && (csr_bcast.priv ==
      `RAPT_PRIV_M
      ? debug.ebreak[2] : csr_bcast.priv == `RAPT_PRIV_S ? debug.ebreak[1] : debug.ebreak[0]);
  wire debug_trigger = commit_fire[0] && head_trap_q[0] && oldest_exception_valid
      && oldest_exception_cause == 6'(`RAPT_CAUSE_BREAKPOINT) && debug.enable;
  wire debug_break_entry = debug_ebreak || debug_trigger;
  assign debug_ebreak = commit_fire[0] && !head_trap_q[0]
      && commit_uop[0].execute.sys.ebreak && debug_ebreak_enabled;
  // Give a retiring non-clean ordering point a request-low cycle before the
  // debug clean. Its held DONE must not acknowledge a different transaction.
  logic head_drain_prev_q;
  always_ff @(posedge clock) head_drain_prev_q <= !reset && head_drain_q;
  assign debug_drain_req = debug_halt && rob_empty && !flush_apply && !head_drain_prev_q
      && !debug_halt_flushed;
  assign debug_halt_flush = debug_drain_req && !recieved_trap && rou_lsu.sq_empty && writeback_done;
  always_ff @(posedge clock) begin
    if (reset || !debug_halt) debug_halt_flushed <= 1'b0;
    else if (debug_halt_flush) debug_halt_flushed <= 1'b1;
  end
  always_ff @(posedge clock) begin
    if (reset || !debug.enable) begin
      debug_stop_q <= 1'b0;
      debug_step_issued_q <= 1'b0;
      debug_resume_q <= 1'b0;
      debug_cause_q <= 3'd3;
    end else begin
      // Acknowledge only after the ordinary registered flush redirect applies.
      debug_resume_q <= debug_resume_flush;
      if (debug_resume_flush) begin
        debug_stop_q <= 1'b0;
        debug_step_issued_q <= 1'b0;
      end else begin
        // Consume the token at rename -> skid, before any execution endpoint.
        // Only lane zero is accepted. AMOs (including their internal work) and
        // expanded compressed instructions each have one architectural owner.
        if (debug.step && enq_fire[0]) debug_step_issued_q <= 1'b1;
        if (debug_break_entry || (debug.step && head0_valid)) begin
          debug_stop_q  <= 1'b1;
          debug_cause_q <= debug_trigger ? 3'd2 : debug_ebreak ? 3'd1 : dm_haltreq_i ? 3'd3 : 3'd4;
        end
      end
    end
  end
  assign halted_o = debug_halt && rob_empty && debug_halt_flushed;
  assign halt_pc_o = commit_npc_q;
  assign commit_fire_o = commit_count != 0 && !debug_break_entry;
  assign async_trap_pending = !debug_halt && (!debug.step || debug.stepie)
      && (csr_bcast.bus_error_int || clint_sw_trap || clint_timer_trap
          || clint_ext_trap || s_int_pending);
  assign async_trap_cause = csr_bcast.bus_error_int
      ? XLEN'(`RAPT_BUS_ERROR_IRQ) | (XLEN'(1) << (XLEN-1))
      : clint_ext_trap
      ? XLEN'(`RAPT_CAUSE_MEI) | (XLEN'(1) << (XLEN-1))
      : clint_sw_trap ? XLEN'(`RAPT_CAUSE_MSI) | (XLEN'(1) << (XLEN-1))
      : clint_timer_trap ? XLEN'(`RAPT_CAUSE_MTI) | (XLEN'(1) << (XLEN-1)) : s_int_cause;
  function automatic logic serializing(input UopT u);
    return u.execute.sys.valid || u.execute.sys.fence_i
        || (u.execute.sys.fence && u.execute.sys.kind != rapt_pkg::SYS_CBO_ZERO);
  endfunction
  function automatic logic is_vector_memory(input UopT u);
`ifdef RAPT_V_EXTENSION
    begin
      /* verilator lint_off UNUSEDSIGNAL */
      automatic rapt_pkg::uop_t v = rapt_pkg::uop_t'(u);
      /* verilator lint_on UNUSEDSIGNAL */
      return ($bits(
          UopT
      ) == $bits(
          v
      )) && v.execute.vector && (v.imm[6:0] == 7'h07 || v.imm[6:0] == 7'h27);
    end
`else
    return 1'b0 & (|u.pc);
`endif
  endfunction
  function automatic logic drains_sq_before_commit(input UopT u);
    // CBO.ZERO owns a speculative SQ entry.
    // It must commit that entry before it can drain, just like other stores.
    // SQ order preserves older stores, and the resident blocks load forwarding
    // until the complete zero block has drained. Fences/CBOM own no SQ entry.
    logic drains_without_sq;
    if (u.execute.sys.kind == rapt_pkg::SYS_FENCE) return !u.imm[1];
    drains_without_sq = !u.execute.memory.store
        || u.execute.sys.kind == rapt_pkg::SYS_CBO_CLEAN
        || u.execute.sys.kind == rapt_pkg::SYS_CBO_INVAL;
    return drains_without_sq && (u.execute.sys.fence || u.execute.sys.fence_i
        || (u.execute.sys.valid && u.execute.sys.kind != rapt_pkg::SYS_NORMAL
            && u.execute.sys.kind != rapt_pkg::SYS_TRANSLATION
            && u.execute.sys.kind != rapt_pkg::SYS_WRS));
  endfunction
  function automatic logic control_flow(input UopT u);
    return u.execute.branch.conditional || u.execute.branch.jump || u.execute.branch.indirect;
  endfunction
  function automatic logic fetch_csr_changes(input logic [11:0] addr);
    return addr == `RAPT_CSR_SATP___ || addr ==
    `RAPT_CSR_MENVCFG
    || addr == `RAPT_CSR_VSATP____ || addr ==
    `RAPT_CSR_HGATP
    || addr ==
    `RAPT_CSR_HENVCFG
    || addr == `RAPT_CSR_HSTATUS || addr ==
    `RAPT_CSR_VSSTATUS
    || (addr >= `RAPT_CSR_HSTATEEN0 && addr <= `RAPT_CSR_HSTATEEN3) || addr == `RAPT_CSR_PMPCFG0 ||
        addr ==
    `RAPT_CSR_PMPCFG1
    || addr == `RAPT_CSR_PMPCFG2 || addr ==
    `RAPT_CSR_PMPCFG3
    || (addr >= `RAPT_CSR_PMPADDR0 && addr <= `RAPT_CSR_PMPADDR15);
  endfunction
  function automatic retire_uop_t compact_retire_uop(input UopT u,
                                                     input rapt_pkg::tage_meta_t meta);
    retire_uop_t result;
    result = '0;
    result.schedule.domain = u.schedule.domain;
    result.execute.int_op.atomic_sc = u.execute.int_op.alu == `RAPT_ATO_SC__;
    result.execute.branch.conditional = u.execute.branch.conditional;
    result.execute.branch.jump = u.execute.branch.jump;
    result.execute.branch.indirect = u.execute.branch.indirect;
    result.execute.branch.ras = u.execute.branch.ras;
    result.execute.branch.tage_meta = meta;
    result.execute.sys.valid = u.execute.sys.valid;
    result.execute.sys.ecall = u.execute.sys.ecall;
    result.execute.sys.ebreak = u.execute.sys.ebreak;
    result.execute.sys.fence_i = u.execute.sys.fence_i;
    result.execute.sys.fence = u.execute.sys.fence;
    result.execute.sys.mret = u.execute.sys.mret;
    result.execute.sys.sret = u.execute.sys.sret;
    result.execute.sys.kind = u.execute.sys.kind;
`ifdef RAPT_V_EXTENSION
    begin
      // Custom ROU harnesses may supply a scalar-only uop type.
      /* verilator lint_off UNUSEDSIGNAL */
      automatic rapt_pkg::uop_t v = rapt_pkg::uop_t'(u);
      /* verilator lint_on UNUSEDSIGNAL */
      result.vset = ($bits(UopT) == $bits(v)) && v.execute.vset;
    end
`endif
    result.fetch_csr_change = fetch_csr_changes(u.imm[11:0]);
    result.c = u.c;
`ifdef RAPT_UOP_HAS_INST
    result.inst = u.inst;
`endif
`ifdef RAPT_RVFI
    result.rvfi_inst = u.rvfi_inst;
`endif
    result.pc = u.pc[PcW-1:1];
    return result;
  endfunction
  function automatic UopT without_prediction(input UopT u);
    UopT result;
    result = u;
    result.execute.branch.predicted_taken = 1'b0;
    return result;
  endfunction
  function automatic logic older_rob_owner(input logic [RBits-1:0] lhs, rhs);
    // Equivalent to `RAPT_ROB_YOUNGER(rhs, lhs, rob_head)`, but subtract-then-
    // compare maps shorter on the oldest-exception tracker path (W4 RV64 OOC:
    // the three-compare form cost 0.29 ns there). Keep this form at this site.
    // Configured ROB sizes are powers of two; retain the generic modulo case
    // for parameterized tests. Both compare circular distance from the head.
    if ((ROB_SIZE & (ROB_SIZE - 1)) == 0) return RBits'(lhs - rob_head) < RBits'(rhs - rob_head);
    else
      return (int'(lhs) + ROB_SIZE - int'(rob_head)) % ROB_SIZE
          < (int'(rhs) + ROB_SIZE - int'(rob_head)) % ROB_SIZE;
  endfunction
  // Serial admission guarantees a sole owner at the head. The admission
  // register therefore supplies its retire flag without a ROB-indexed read.
  function automatic logic commit_special(input int e, input logic head_serial);
`ifdef SYNTHESIS
    return head_serial || rob_entry[e].trap || rob_atomic[e];
`else
    return head_serial || rob_entry[e].trap || rob_atomic[e] || rob_entry[e].difftest_skip;
`endif
  endfunction
  function automatic logic fetch_uop_changes(input logic [RBits-1:0] idx);
    /* verilator lint_off UNUSEDSIGNAL */
    retire_uop_t u;
    /* verilator lint_on UNUSEDSIGNAL */
    u = commit_uop[0];
    return rob_entry[idx].trap || u.execute.sys.ecall || u.execute.sys.ebreak
        || u.execute.sys.mret || u.execute.sys.sret || u.execute.sys.fence_i
        || (rob_entry[idx].csr_wen && u.fetch_csr_change);
  endfunction
  if (!(NumSlots > 0 && ScanEntries >= NumSlots && RenameWidth > 0
      && CommitWidth > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_rou configuration");
  end
  // The dispatch window offers ScanEntries - 2 * NumSlots ranked ROB owners
  // plus carried and live allocation lanes.
  if (!(ScanEntries > 2 * NumSlots && ROB_SIZE >= ScanEntries - 2 * NumSlots
      && ROB_SIZE >= CommitWidth)) begin : g_invalid_config_1
    $error("Invalid rapt_rou configuration");
  end
  if (!((DirectDispatch && SteerCandidates == NumSlots)
      || SteerCandidates == ScanEntries
      || SteerCandidates == ScanEntries - NumSlots)) begin : g_invalid_steer_candidates
    $error("Invalid rapt_rou steer candidate configuration");
  end
  if (!(OperandSpillEntries >= NumSlots && OperandSpillEntries <= ROB_SIZE)) begin : g_invalid_spill
    $error("Invalid rapt_rou operand spill configuration");
  end
  if (!(IIQ_SIZE >= RenameWidth && IIQ_SIZE >= NumSlots)) begin : g_invalid_config_2
    $error("Invalid rapt_rou configuration");
  end
`ifndef SYNTHESIS
  if (!(rnu_rou.Width == RenameWidth && rou_cmu.Width == CommitWidth)) begin : g_invalid_config_3
    $error("Invalid rapt_rou configuration");
  end
  if (!(checkpoint_release.Ports == NumCompletions)) begin : g_invalid_config_4
    $error("Invalid rapt_rou configuration");
  end
`endif
  if (!(NumDependencies >= 3 && $bits(
          dispatch[0].dep_valid
      ) == NumDependencies)) begin : g_invalid_config_5
    $error("Invalid rapt_rou configuration");
  end
  if (!(CheckpointEntries > 0)) begin : g_invalid_config_6
    $error("Invalid rapt_rou configuration");
  end
`ifndef SYNTHESIS
  if (!(rnu_rou.CheckpointBits == CheckpointBits)) begin : g_invalid_config_7
    $error("Invalid rapt_rou configuration");
  end
  if (!(recovery.CheckpointBits == CheckpointBits)) begin : g_invalid_config_8
    $error("Invalid rapt_rou configuration");
  end
`endif
  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_rob_owner_view
    assign rob_entry_busy[e] = rob_entry[e].state != rapt_pkg::ROB_CM;
    assign rob_entry_executing[e] = rob_entry[e].state == rapt_pkg::ROB_EX;
    assign rob_dispatch_pending[e] = rob_entry[e].state == rapt_pkg::ROB_DP;
    assign rob_owner_generation[e] = rob_entry[e].generation;
    assign rob_owner_prd[e] = rob_entry[e].prd;
    assign rob_owner_rd[e] = rob_entry[e].rd;
    assign completion_owner.generation[e] = rob_entry[e].generation;
    assign completion_owner.prd[e] = rob_entry[e].prd;
    assign completion_owner.rd[e] = rob_entry[e].rd;
  end
  rapt_rob_age_mask #(
      .Entries  (ROB_SIZE),
      .IndexBits(RBits)
  ) recovery_dispatch_mask (
      .pending(rob_dispatch_pending),
      .fence(recovery_pending),
      .head(rob_head),
      .owner(recovery_owner),
      .eligible(rob_dispatch_eligible)
  );
  assign completion_owner.live = rob_entry_busy;
  assign completion_owner.executing = rob_entry_executing;
`ifdef RAPT_V_EXTENSION
  assign rob_vector_mem_live = rob_entry_busy & rob_vector_mem;
`else
  assign rob_vector_mem_live = '0;
`endif

  logic [RBits-1:0] completion_index[NumCompletions];
  logic final_candidate_valid[NumCompletions];
  logic [GenerationBits-1:0] completion_generation[NumCompletions];
  logic [PLEN-1:0] completion_prd[NumCompletions];
  logic [RLEN-1:0] completion_rd[NumCompletions];
  for (genvar p = 0; p < NumCompletions; p++) begin : g_completion_guard_view
    assign final_candidate_valid[p] = completion[p].valid;
    assign completion_index[p] = completion[p].dest;
    assign completion_generation[p] = completion[p].generation;
    assign completion_prd[p] = completion[p].prd;
    assign completion_rd[p] = completion[p].rd;
  end
  if (ValidateCompletionInputs) begin : g_validate_completion_inputs
    for (genvar p = 0; p < NumCompletions; p++) begin : g_final_guard
      rapt_completion_guard #(
          .Entries(ROB_SIZE),
          .IndexBits(RBits),
          .GenerationBits(GenerationBits),
          .PhysBits(PLEN),
          .ArchBits(RLEN),
          .EnforcePayload(1'b1)
      ) guard (
          .candidate_valid(final_candidate_valid[p]),
          .candidate_index(completion_index[p]),
          .candidate_generation(completion_generation[p]),
          .candidate_prd(completion_prd[p]),
          .candidate_rd(completion_rd[p]),
          .live(rob_entry_busy),
          .executing(rob_entry_executing),
          .owner_generation(rob_owner_generation),
          .owner_prd(rob_owner_prd),
          .owner_rd(rob_owner_rd),
          .accept(completion_valid[p]),
          .identity_match(completion_identity_match[p]),
          .payload_match(completion_payload_match[p])
      );
    end
  end else begin : g_trusted_completion_inputs
    for (genvar p = 0; p < NumCompletions; p++) begin : g_accept
      assign completion_valid[p] = completion[p].valid;
      assign completion_identity_match[p] = completion[p].valid;
      assign completion_payload_match[p] = completion[p].valid;
      `RAPT_SVA_IMPLY(clock, reset, ROU_ACCEPTED_COMPLETION_INDEX, completion[p].valid,
                      int'(completion[p].dest) < ROB_SIZE)
      `RAPT_SVA_IMPLY(clock, reset, ROU_ACCEPTED_COMPLETION_OWNER,
                      completion[p].valid && int'(completion[p].dest) < ROB_SIZE,
                      rob_entry_busy[completion[p].dest]
          && rob_entry_executing[completion[p].dest]
          && rob_owner_generation[completion[p].dest] == completion[p].generation
          && rob_owner_prd[completion[p].dest] == completion[p].prd
          && rob_owner_rd[completion[p].dest] == completion[p].rd)
    end
  end
  for (genvar p = 0; p < NumCompletions; p++) begin : g_control_flow_completion
    if (ControlFlowPorts[p]) begin : g_resolve
      wire [RBits-1:0] owner = completion[p].dest;
      wire [CheckpointBits-1:0] checkpoint = rob_checkpoint[owner];
      wire has_target = int'(owner) < ROB_SIZE && rob_checkpoint_valid[owner]
          && int'(checkpoint) < CheckpointEntries;
      assign prediction_index[p] = checkpoint;
      // Decode has already corrected direct jumps. Only conditional and
      // indirect branches carry a checkpoint prediction into execution.
      assign completion_mispredict[p] = has_target
          ? (completion[p].npc[PcW-1:1] != prediction[p][PcW-1:1]
              || (rob_conditional[owner]
                  && completion[p].btaken != prediction[p][0]))
          : completion[p].mispredict;
      if (EarlyBranchRecovery && p == BranchPortIdx) begin : g_early_branch_recovery
        wire [RBits-1:0] eb_owner = early_branch.dest;
        wire [CheckpointBits-1:0] eb_checkpoint = rob_checkpoint[eb_owner];
        wire eb_has_target = int'(eb_owner) < ROB_SIZE && rob_checkpoint_valid[eb_owner]
            && int'(eb_checkpoint) < CheckpointEntries;
        wire eb_mispredict = eb_has_target
            ? (early_branch.npc[PcW-1:1] != prediction[NumCompletions+NumSlots][PcW-1:1]
                || (rob_conditional[eb_owner]
                    && early_branch.btaken != prediction[NumCompletions+NumSlots][0]))
            : early_branch.mispredict;
        assign prediction_index[NumCompletions+NumSlots] = eb_checkpoint;
        assign recovery_candidate_valid[p] = early_branch.valid
            && early_branch.updates.control_flow && eb_mispredict && !early_branch.trap
            && !rob_trap[eb_owner] && rob_control_flow[eb_owner];
        assign recovery_candidate_index[p] = eb_owner;
        assign recovery_candidate_generation[p] = early_branch.generation;
        assign recovery_candidate_payload[p] = {early_branch.npc, early_branch.btaken};
      end else begin : g_registered_branch_recovery
        assign recovery_candidate_valid[p] = completion_valid[p]
            && completion[p].updates.control_flow
            && completion_mispredict[p] && !completion[p].trap
            && !rob_trap[owner] && rob_control_flow[owner];
        // Only valid publishes this payload; the verdict need not gate target data.
        assign recovery_candidate_index[p] = owner;
        assign recovery_candidate_generation[p] = completion_generation[p];
        assign recovery_candidate_payload[p] = {completion[p].npc, completion[p].btaken};
      end
      assign checkpoint_release.valid[p] = completion_valid[p]
          && completion[p].updates.control_flow && !completion_mispredict[p] && !completion[p].trap
          && int'(owner) < ROB_SIZE && rob_checkpoint_valid[owner] && rob_control_flow[owner];
      assign checkpoint_release.checkpoint[p] = checkpoint_release.valid[p] ? checkpoint : '0;
    end else begin : g_no_control_flow
      assign prediction_index[p] = '0;
      assign completion_mispredict[p] = 1'b0;
      assign recovery_candidate_valid[p] = 1'b0;
      assign recovery_candidate_index[p] = '0;
      assign recovery_candidate_generation[p] = '0;
      assign recovery_candidate_payload[p] = '0;
      assign checkpoint_release.valid[p] = 1'b0;
      assign checkpoint_release.checkpoint[p] = '0;
      `RAPT_SVA_IMPLY(clock, reset, ROU_CONTROL_FLOW_PORT, completion[p].valid,
                      !completion[p].updates.control_flow)
    end
  end
  rapt_recovery_pending #(
      .Entries(ROB_SIZE),
      .Ports(NumCompletions),
      .PortMask(ControlFlowPorts),
      .CandidatesValidated(1'b1),
      .Xlen(PcW + 1),
      .GenerationBits(GenerationBits)
  ) recovery_request (
      .clock(clock),
      .reset(reset),
      .flush(flush_pipe || fast_rewind_fire),
      .live(rob_entry_busy),
      .head(rob_head),
      .owner_generation(rob_owner_generation),
      .candidate_generation(recovery_candidate_generation),
      .candidate_valid(recovery_candidate_valid),
      .candidate_index(recovery_candidate_index),
      .candidate_target(recovery_candidate_payload),
      .pending(recovery_pending),
      .owner(recovery_owner),
      .target(recovery_payload),
      .generation(recovery_generation)
  );
  assign {recovery_target, recovery_taken} = recovery_payload;
  assign recovery_owner_current = int'(recovery_owner) < ROB_SIZE
      && rob_entry_busy[recovery_owner]
      && rob_owner_generation[recovery_owner] == recovery_generation;
  assign recovery.pending = recovery_pending || debug_resume_flush;
  assign recovery.redirect_valid = debug_resume_flush || (recovery_pending && recovery_owner_current
      && (!recovery_announced
          || recovery_owner != recovery_announced_owner
          || recovery_generation != recovery_announced_generation
          || recovery_target != recovery_announced_target));
  // Only the already-announced, nontrapping recovery owner can preserve the
  // target stream across precise cleanup. An older exception, interrupt,
  // serializing operation or a newly superseding recovery still flushes it.
  assign recovery.preserve_fetch = flush_pipe && commit_branch_mispredict
      && !recieved_trap && !debug_halt_flush && !debug.step && !debug_break_entry && !head_trap_q[0]
      && !serialize_in_flight && !rob_atomic[h0]
      && recovery_pending && recovery_owner_current && recovery_announced
      && !recovery.redirect_valid && branch_commit == recovery_owner;
  assign recovery.taken = recovery_taken;
  assign recovery.owner = recovery_owner;
  assign recovery.head = rob_head;
  assign recovery.generation = recovery_generation;
  assign recovery.target = debug_resume_flush ? debug.resume_pc : recovery_target;
  assign recovery.checkpoint_valid = recovery_pending && recovery_owner_current
      && rob_checkpoint_valid[recovery_owner];
  assign recovery.checkpoint = rob_checkpoint[recovery_owner];
  logic [ROB_SIZE-1:0] rob_older_mask;
  rapt_rob_age_mask #(
      .Entries  (ROB_SIZE),
      .IndexBits(RBits)
  ) recovery_younger_mask (
      .pending(rob_entry_busy),
      .fence(1'b1),
      .head(rob_head),
      .owner(recovery_owner),
      .eligible(rob_older_mask)
  );
  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_rob_younger
    assign rob_younger[e] = rob_entry_busy[e] && !rob_older_mask[e] && RBits'(e) != recovery_owner;
  end
  logic any_recovery_candidate;
  always_comb begin
    any_recovery_candidate = 1'b0;
    for (int p = 0; p < NumCompletions; p++) any_recovery_candidate |= recovery_candidate_valid[p];
  end
  wire recovery_owner_wb_or_completing =
      (rob_entry[recovery_owner].state == rapt_pkg::ROB_WB)
      || (EarlyBranchRecovery && completion_valid[BranchPortIdx]
          && completion[BranchPortIdx].dest == recovery_owner
          && completion[BranchPortIdx].updates.control_flow);
  assign fast_rewind_fire = DirectDispatch && DirectRenameInput && FastBranchRewind
      && recovery_pending && recovery_owner_current && recovery_owner_wb_or_completing
      && !debug_resume_flush && !debug_halt && !debug.step && !recieved_trap
      && !flush_pipe && !reset && !any_recovery_candidate && !serialize_in_flight
      && !lsu_younger_busy_i
      && (recovery.redirect_valid
          ? (recovery.checkpoint_valid && checkpoint_restore_hit_i)
          : (recovery_announced && checkpoint_restore_hit_i));
  assign recovery.fast_rewind = fast_rewind_fire;
  // Host-observable pulse for quantifying how often completion-time recovery
  // can overlap target-side I-cache work with the later precise ROB cleanup.
  logic pmu_recovery_redirect  /* verilator public_flat_rd */;
  assign pmu_recovery_redirect = recovery.redirect_valid;
  always_ff @(posedge clock) begin
    if (reset || flush_pipe || fast_rewind_fire || !recovery_pending) begin
      recovery_announced <= 1'b0;
      // Metadata comparisons are ignored while !recovery_announced. Every
      // new announcement captures the complete identity/target together.
    end else if (recovery.redirect_valid) begin
      recovery_announced <= 1'b1;
      recovery_announced_owner <= recovery_owner;
      recovery_announced_target <= recovery_target;
      recovery_announced_generation <= recovery_generation;
    end
  end
  // UOQ -> ROB allocation remains an ordered prefix. In buffered mode this
  // boundary depends only on ROB/serialization resources; execution-domain
  // capacity is consumed by the independent ROB_DP steering boundary below.
  // Wait for the registered ROB-empty flag before admitting a
  // serializing instruction. Commit grants and asynchronous interrupt pending
  // then stay off the dispatch, register-file and issue-queue admission paths.
  wire serial_can_enter = rob_empty;
  rapt_dispatch_admit #(
      .Width(NumSlots)
  ) admission (
      .reset(reset),
      .flush(flush_pipe),
      .halt(debug_halt),
      .serial_in_flight(serialize_in_flight),
      .rob_empty(serial_can_enter),
      .recovery_pending(recovery_pending),
      .present(admission_present),
      .rob_available(admission_rob_available),
      .serial(admission_serial),
      .endpoint_ready(allocation_endpoint_ready),
      .eligible(admission_eligible),
      .accepted(deq_fire),
      .count(dispatch_count),
      .stop_reason(dispatch_stop)
  );

  // Allocated owners wait in ROB_DP and are steered to execution domains
  // through a registered window (rapt_rob_dispatch_window): the full-ROB age
  // ranking finishes before the edge instead of feeding operand reads and
  // queue writes. Each lane carries the owner's immutable steering payload:
  // generation, destination/stale PRF tags, execution domain, and spill slot.
  typedef struct packed {
    logic [GenerationBits-1:0] generation;
    logic [PLEN-1:0] prs;
    logic [PLEN-1:0] prd;
    rapt_pkg::execution_domain_t domain;
    logic [SpillBits-1:0] spill;
  } steer_payload_t;
  localparam int SteerPayloadBits = $bits(steer_payload_t);
  /* verilator lint_off UNUSEDSIGNAL */
  logic window_candidate_valid[ScanEntries];
  logic window_candidate_ready[ScanEntries];
  logic [SteerPayloadBits-1:0] candidate_payload[ScanEntries];
  logic window_prefetch_valid[WindowResident];
  logic [SteerPayloadBits-1:0] window_prefetch_payload[WindowResident];
  /* verilator lint_on UNUSEDSIGNAL */
  UopT candidate_uop[ActiveSteerCandidates];
  logic [RBits-1:0] active_dispatch_index[ActiveSteerCandidates];
  steer_payload_t active_meta[ActiveSteerCandidates];
  logic active_endpoint_fire[ActiveSteerCandidates];
  logic selected_in_range[NumSlots];
  logic selected_active[NumSlots];
  logic [ActiveCandidateBits-1:0] active_slot[NumSlots];
  logic allocation_zero_elim[NumSlots];
  for (genvar s = 0; s < NumSlots; s++) begin : g_zero_elim
    assign allocation_zero_elim[s] = uoq_uops[deq_index[s]].execute.int_op.zero_idiom
        && uoq_uops[deq_index[s]].rd != '0 && uoq_prd[deq_index[s]] == '0
        && !uoq_uops[deq_index[s]].trap && !uoq_uops[deq_index[s]].execute.sys.valid;
  end
  if (!DirectDispatch) begin : g_window_dispatch
    logic [SteerPayloadBits-1:0] entry_payload[ROB_SIZE];
    logic [SteerPayloadBits-1:0] incoming_payload[NumSlots];
    logic window_incoming_valid[NumSlots];
    for (genvar e = 0; e < ROB_SIZE; e++) begin : g_entry_payload
      assign entry_payload[e] = {
        rob_entry[e].generation,
        rob_entry[e].prs,
        rob_entry[e].prd,
        uop_pl[e].schedule.domain,
        rob_dp_spill[e]
      };
    end
    for (genvar s = 0; s < NumSlots; s++) begin : g_incoming_payload
      assign window_incoming_valid[s] = deq_fire[s] && !allocation_zero_elim[s];
      assign incoming_payload[s] = {
        rob_next_generation[rob_alloc[s]],
        uoq_prs[deq_index[s]],
        uoq_prd[deq_index[s]],
        uoq_uops[deq_index[s]].schedule.domain,
        spill_allocate_index[s]
      };
    end
    logic oldest_vec_mem_valid;
    logic [RBits-1:0] oldest_vec_mem_owner;
    always_comb begin
      oldest_vec_mem_valid = 1'b0;
      oldest_vec_mem_owner = rob_head;
      for (int k = 0; k < ROB_SIZE; k++) begin
        automatic logic [RBits-1:0] idx = RBits'((int'(rob_head) + k) % ROB_SIZE);
        if (!oldest_vec_mem_valid && rob_vector_mem_live[idx]) begin
          oldest_vec_mem_valid = 1'b1;
          oldest_vec_mem_owner = idx;
        end
      end
    end
    logic [ROB_SIZE-1:0] vec_mem_older_mask, window_dispatch_eligible;
    rapt_rob_age_mask #(
        .Entries  (ROB_SIZE),
        .IndexBits(RBits)
    ) vec_mem_dispatch_mask (
        .pending(rob_dispatch_pending),
        .fence(oldest_vec_mem_valid),
        .head(rob_head),
        .owner(oldest_vec_mem_owner),
        .eligible(vec_mem_older_mask)
    );
    for (genvar e = 0; e < ROB_SIZE; e++) begin : g_window_vec_mem_gate
      wire scalar_mem_entry = uop_pl[e].schedule.domain == rapt_pkg::DOMAIN_MEMORY;
      assign window_dispatch_eligible[e] = rob_dispatch_eligible[e]
          && !(scalar_mem_entry && oldest_vec_mem_valid && !vec_mem_older_mask[e]);
    end
    rapt_rob_dispatch_window #(
        .Entries(ROB_SIZE),
        .Width(NumSlots),
        .ScanEntries(ScanEntries),
        .IndexBits(RBits),
        .PayloadBits(SteerPayloadBits),
        .AllocationBypass(1'b0)
    ) select (
        .clock(clock),
        .reset(reset),
        .flush(flush_pipe),
        .pending(rob_dispatch_pending),
        .eligible(window_dispatch_eligible),
        .head(rob_head),
        .entry_payload(entry_payload),
        .incoming_valid(window_incoming_valid),
        .incoming_index(rob_alloc),
        .incoming_payload(incoming_payload),
        .endpoint_ready(window_candidate_ready),
        .candidate_valid(window_candidate_valid),
        .candidate_index(dispatch_index),
        .candidate_payload(candidate_payload),
        .candidate_incoming(dispatch_from_allocation),
        .candidate_source_slot(dispatch_source_slot),
        .accepted(endpoint_fire),
        .candidate_count(steer_candidate_count),
        .accepted_count(endpoint_count),
        .bypass_count(steer_bypass_count),
        .oldest_blocked(steer_oldest_blocked),
        .prefetch_valid(window_prefetch_valid),
        .prefetch_payload(window_prefetch_payload)
    );
  end else begin : g_direct_dispatch
    logic lane_older_vec_mem[NumSlots];
    always_comb begin
      automatic logic seen;
      seen = |rob_vector_mem_live;
      for (int s = 0; s < NumSlots; s++) begin
        lane_older_vec_mem[s] = seen;
        seen |= admission_present[s] && is_vector_memory(uoq_uops[deq_index[s]]);
      end
    end
    logic pre_elig[NumSlots];
    for (genvar s = 0; s < NumSlots; s++) begin : g_pre_elig
      wire vec_mem_blocks_scalar_mem = lane_older_vec_mem[s]
          && (uoq_uops[deq_index[s]].schedule.domain == rapt_pkg::DOMAIN_MEMORY);
      wire base_ok = admission_present[s] && admission_rob_available[s]
          && !reset && !flush_pipe && !debug_halt && !recovery_pending
          && !serialize_in_flight && (!admission_serial[s] || (s == 0 && serial_can_enter))
          && !vec_mem_blocks_scalar_mem;
      if (s == 0) begin : g_first
        assign pre_elig[0] = base_ok;
      end else begin : g_next
        assign pre_elig[s] = pre_elig[s-1] && !admission_serial[s-1] && base_ok;
      end
    end
    for (genvar c = 0; c < ScanEntries; c++) begin : g_direct_scan
      if (c < NumSlots) begin : g_lane
        assign window_candidate_valid[c] = pre_elig[c] && !allocation_zero_elim[c];
        assign dispatch_index[c] = rob_alloc[c];
        assign candidate_payload[c] = {
          rob_next_generation[rob_alloc[c]],
          uoq_prs[deq_index[c]],
          uoq_prd[deq_index[c]],
          uoq_uops[deq_index[c]].schedule.domain,
          {SpillBits{1'b0}}
        };
        assign dispatch_from_allocation[c] = 1'b1;
        assign dispatch_source_slot[c] = SlotBits'(c);
        assign endpoint_fire[c] = window_candidate_valid[c] && window_candidate_ready[c];
      end else begin : g_unused
        assign window_candidate_valid[c] = 1'b0;
        assign dispatch_index[c] = '0;
        assign candidate_payload[c] = '0;
        assign dispatch_from_allocation[c] = 1'b0;
        assign dispatch_source_slot[c] = '0;
        assign endpoint_fire[c] = 1'b0;
      end
    end
    for (genvar r = 0; r < WindowResident; r++) begin : g_no_prefetch
      assign window_prefetch_valid[r] = 1'b0;
      assign window_prefetch_payload[r] = '0;
    end
    always_comb begin
      steer_candidate_count = 0;
      endpoint_count = 0;
      for (int s = 0; s < NumSlots; s++) begin
        steer_candidate_count += int'(window_candidate_valid[s]);
        endpoint_count += int'(endpoint_fire[s]);
      end
      steer_bypass_count = endpoint_count;
      steer_oldest_blocked = window_candidate_valid[0] && !endpoint_fire[0];
    end
  end
  for (genvar c = 0; c < ScanEntries; c++) begin : g_window_bridge
    if (c < SteerCandidates) begin : g_exposed
      assign candidate_valid[c] = window_candidate_valid[c];
      assign window_candidate_ready[c] = candidate_ready[c];
    end else begin : g_hidden
      assign window_candidate_ready[c] = 1'b0;
    end
    if (c >= ActiveSteerCandidates) begin : g_inactive_contract
`ifdef RAPT_SVA_ACTIVE
      wire sva_rst = reset || flush_pipe;
      wire lane_idle = !window_candidate_valid[c] && !endpoint_fire[c]
          && !dispatch_from_allocation[c];
`endif
      `RAPT_SVA(clock, sva_rst, ROB_BYPASS_LANE_IDLE, lane_idle)
    end
  end
  for (genvar c = 0; c < ActiveSteerCandidates; c++) begin : g_active_candidate
    assign active_dispatch_index[c] = dispatch_index[c];
    assign active_meta[c] = steer_payload_t'(candidate_payload[c]);
    assign active_endpoint_fire[c] = endpoint_fire[c];
    if (!DirectDispatch) begin : g_meta_sva
`ifdef RAPT_SVA_ACTIVE
      wire sva_rst = reset || flush_pipe;
      wire meta_valid = window_candidate_valid[c];
      wire meta_match = active_meta[c].generation == rob_entry[dispatch_index[c]].generation
          && active_meta[c].prs == rob_entry[dispatch_index[c]].prs
          && active_meta[c].prd == rob_entry[dispatch_index[c]].prd
          && active_meta[c].domain == uop_pl[dispatch_index[c]].schedule.domain
          && active_meta[c].spill == rob_dp_spill[dispatch_index[c]];
`endif
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_STEER_META_MATCH, meta_valid, meta_match)
    end
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_active_select
    wire [ActiveCandidateBits-1:0] raw_slot = ActiveCandidateBits'(selected_candidate[s]);
    assign selected_in_range[s] = int'(selected_candidate[s]) < ActiveSteerCandidates;
    assign selected_active[s] = selected_valid[s] && selected_in_range[s];
    assign active_slot[s] = int'(raw_slot) < ActiveSteerCandidates ? raw_slot : '0;
  end

  if (RegisteredDispatchPayload) begin : g_dispatch_payload
    // Only immutable uop fields are sampled here. Mutable operand values and
    // waiting tags still observe the accepted wake fabric until endpoint fire.
    // Unused operand outputs of the extra read ports and unused uop outputs of
    // ordinary read ports are eliminated; metadata LUTRAM copies are retimed,
    // not doubled.
    for (genvar r = 0; r < WindowResident; r++) begin : g_resident
      UopT uop_q;
      assign spill_read_index[NumSlots+r] = window_prefetch_payload[r][SpillBits-1:0];
      always_ff @(posedge clock) uop_q <= spill_read_uop[NumSlots+r];
`ifdef RAPT_ASSERT_EN
      UopT old_uop_q;
      always_ff @(posedge clock)
        if (window_prefetch_valid[r])
          old_uop_q <= spill_read_uop[NumSlots+r];
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_RESIDENT_PAYLOAD_EQUIVALENT,
                      window_candidate_valid[r], uop_q == old_uop_q)
`endif
      assign candidate_uop[r] = uop_q;
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_PREFETCH_HAS_SPILL, window_prefetch_valid[r],
                      spill_read_valid[NumSlots+r])
    end
    for (genvar s = 0; s < NumSlots; s++) begin : g_carry
      UopT uop_q;
      always_ff @(posedge clock) uop_q <= spill_allocate_uop[s];
`ifdef RAPT_ASSERT_EN
      UopT old_uop_q;
      always_ff @(posedge clock) if (deq_fire[s]) old_uop_q <= spill_allocate_uop[s];
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_CARRY_PAYLOAD_EQUIVALENT,
                      window_candidate_valid[WindowResident+s], uop_q == old_uop_q)
`endif
      assign candidate_uop[WindowResident+s] = uop_q;
    end
  end else begin : g_live_dispatch_payload
    for (genvar c = 0; c < ActiveSteerCandidates; c++) begin : g_candidate
      assign candidate_uop[c] = '0;
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clock) begin
    pmu_dispatch_reason <= dispatch_stop;
    pmu_dispatch_count <= dispatch_count;
    pmu_dispatch_stop_domain <= 0;
    for (int s = 0; s < NumSlots; s++)
    if (dispatch_stop == rapt_pkg::dispatch_stop_t'(rapt_pkg::DispatchStopEndpoint)
        && dispatch_count == s)
      pmu_dispatch_stop_domain <= 32'(uoq_uops[deq_index[s]].schedule.domain);
    pmu_steer_candidates <= 32'(steer_candidate_count);
    pmu_steer_accepted <= 32'(endpoint_count);
    pmu_steer_bypass <= 32'(steer_bypass_count);
    pmu_steer_pending <= 32'($countones(rob_dispatch_pending));
    for (int d = 0; d < NumDomains; d++) pmu_steer_pending_domain[d] <= steer_pending_domain[d];
    pmu_steer_oldest_blocked <= steer_oldest_blocked;
    pmu_steer_blocked_domain <= candidate_valid[0] ? 32'(candidate_domain[0]) : '0;
  end
  always_comb begin
    for (int d = 0; d < NumDomains; d++) begin
      steer_pending_domain[d] = '0;
      for (int e = 0; e < ROB_SIZE; e++)
      steer_pending_domain[d] += 32'(rob_dispatch_pending[e]
            && int'(uop_pl[e].schedule.domain) == d);
    end
  end
`endif
  for (genvar c = 0; c < SteerCandidates; c++) begin : g_candidate_domain
    if (c < ActiveSteerCandidates) begin : g_active
      always_comb begin
        candidate_domain[c] = rapt_pkg::execution_domain_t'(0);
        if (candidate_valid[c]) candidate_domain[c] = active_meta[c].domain;
      end
    end else begin : g_inactive
      assign candidate_domain[c] = rapt_pkg::execution_domain_t'(0);
    end
  end
  // Compute allocation operands/dependencies once per physical allocation port.
  // ROB, spill, and FP source writes consume this record.
  SlotT allocation[NumSlots];
  rapt_pkg::tage_meta_t uoq_tage_meta[IIQ_SIZE];
  retire_data_t allocation_retire_data[NumSlots];
  UopT fp_allocate_uop[NumSlots];
  CompletionT fp_operand_wake[NumCompletions], fp_file_wake[NumCompletions];
  localparam int VectorFpPort = Cfg.integer_system_port;
  localparam int ScalarFpPort = rapt_pkg::completion_fpu_port(Cfg);
  localparam logic [31:0] FpFilePorts = ShareVectorFpPort
      ? FpWritePorts & ~(32'd1 << VectorFpPort) : FpWritePorts;
  logic [GenerationBits-1:0] fp_allocate_generation[NumSlots];
  localparam int FpSourceEntries = CompactFpOperands ? OperandSpillEntries : ROB_SIZE;
  localparam int FpSourceBits = rapt_pkg::index_bits(FpSourceEntries);
  logic fp_allocate_ready[NumSlots], fp_checkpoint_valid[NumSlots];
  logic [CheckpointBits-1:0] fp_checkpoint[NumSlots];
  logic [FpSourceBits-1:0] fp_source_write_index[NumSlots], fp_source_read_index[NumSlots];
  rapt_pkg::fp_sources_t fp_alloc_source[NumSlots], fp_resident_source[NumSlots];
  rapt_pkg::fp_sources_t fp_source[NumSlots+1];
  logic [2:0] fp_used[NumSlots+1];
  logic [2:0][63:0] fp_value[NumSlots+1];
  rapt_pkg::fp_wait_t [2:0] fp_wait[NumSlots+1];
  logic fp_commit_valid[CommitWidth], fp_retire_valid[CommitWidth];
  // Ports outside FpWritePorts never set fp_wen; make that structural so the
  // FP result file and resolve bypass do not compare those ports.
  for (genvar p = 0; p < NumCompletions; p++) begin : g_fp_wake
    always_comb begin
      fp_operand_wake[p] = SeparateOperandWake ? operand_wake[p] : completion[p];
      if (!SeparateOperandWake) fp_operand_wake[p].valid = completion_valid[p];
      if (!FpWritePorts[p]) fp_operand_wake[p].fp_wen = 1'b0;
    end
    if (ShareVectorFpPort && p == ScalarFpPort) begin : g_vector_move
      wire vector_write = fp_operand_wake[VectorFpPort].valid
          && fp_operand_wake[VectorFpPort].fp_wen && !fp_operand_wake[VectorFpPort].trap;
      assign fp_file_wake[p] = vector_write ? fp_operand_wake[VectorFpPort] : fp_operand_wake[p];
      `RAPT_SVA_IMPLY(clock, reset, FP_SERIAL_VECTOR_WRITE, vector_write,
                      !(fp_operand_wake[p].valid && fp_operand_wake[p].fp_wen))
    end else begin : g_scalar
      assign fp_file_wake[p] = fp_operand_wake[p];
    end
    `RAPT_SVA_IMPLY(clock, reset, FP_WRITER_PORT, completion_valid[p] && completion[p].fp_wen,
                    FpWritePorts[p])
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_fp_rename_ports
    assign fp_allocate_uop[s] = uoq_uops[deq_index[s]];
    assign fp_allocate_generation[s] = rob_next_generation[rob_alloc[s]];
    assign fp_source_write_index[s] = CompactFpOperands
        ? FpSourceBits'(spill_allocate_index[s]) : FpSourceBits'(rob_alloc[s]);
    assign fp_source_read_index[s] = CompactFpOperands
        ? FpSourceBits'(spill_read_index[s]) : FpSourceBits'(active_dispatch_index[active_slot[s]]);
    assign fp_source[s] = DirectDispatch ? fp_alloc_source[s] : fp_resident_source[s];
    assign fp_dispatch_source[s] = fp_source[s];
    assign fp_checkpoint_valid[s] = uoq_checkpoint_valid[deq_index[s]];
    assign fp_checkpoint[s] = uoq_checkpoint[deq_index[s]];
  end
  for (genvar c = 0; c < CommitWidth; c++) begin : g_fp_commit_ports
    assign fp_commit_valid[c] = commit_fire[c] && !head_trap_q[c];
  end
`ifdef RAPT_V_EXTENSION
  localparam bit ScalarRs1Port = 1;
`else
  localparam bit ScalarRs1Port = 0;
`endif
  logic [4:0] fp_scalar_address;
  logic [63:0] fp_scalar_value;
`ifdef RAPT_V_EXTENSION
  assign fp_scalar_address = fp_scalar_rs1_addr;
  assign fp_scalar_rs1_data = fp_scalar_value;
`else
  assign fp_scalar_address = '0;
`endif
  assign fp_source[NumSlots] = fp_read_source;
  assign fp_used[NumSlots] = '1;
  assign operand_read_value = fp_value[NumSlots];
  for (genvar k = 0; k < 3; k++) begin : g_fp_read_ready
    assign fp_read_ready[k] = fp_wait[NumSlots][k] == '0;
  end
  rapt_fp_registers #(
      .UopT(UopT),
      .CompletionT(CompletionT),
      .Entries(ROB_SIZE),
      .AllocateWidth(NumSlots),
      .ReadPorts(NumSlots + 1),
      .StoreDataPorts(TagOnlyDispatch ? NumSlots : 0),
      .ScalarRs1Port(ScalarRs1Port),
      .CommitWidth(CommitWidth),
      .CompletionPorts(NumCompletions),
      .GenerationBits(GenerationBits),
      .SourceEntries(FpSourceEntries),
      .StoreSources(!DirectDispatch),
      .AcceptedWake(SeparateOperandWake),
      .FastRewind(DirectDispatch && DirectRenameInput && FastBranchRewind),
      .Checkpoints(CheckpointEntries),
      .WritePorts(FpFilePorts)
  ) fp_registers (
      .dbg_sel(debug.fpr_sel),
      .dbg_we(debug.fpr_we),
      .dbg_addr(debug.reg_addr[4:0]),
      .dbg_wdata(debug.reg_wdata),
      .dbg_rdata(debug.fpr_rdata),
      .clock,
      .reset,
      .flush(flush_pipe),
      .allocate_valid(deq_fire),
      .allocate_uop(fp_allocate_uop),
      .allocate_index(rob_alloc),
      .allocate_generation(fp_allocate_generation),
      .allocate_ready(fp_allocate_ready),
      .allocate_source(fp_alloc_source),
      .source_allocate_index(fp_source_write_index),
      .source_read_index(fp_source_read_index),
      .resident_source(fp_resident_source),
      .checkpoint_valid(fp_checkpoint_valid),
      .checkpoint_id(fp_checkpoint),
      .rewind(fast_rewind_fire),
      .restore_id(recovery.checkpoint),
      .younger(rob_younger),
      .read_source(fp_source),
      .read_used(fp_used),
      .read_wait(fp_wait),
      .owner_pr(completion_owner.fp_prd),
      .read_value(fp_value),
      .scalar_address(fp_scalar_address),
      .scalar_value(fp_scalar_value),
      .completion(fp_file_wake),
      .commit_valid(fp_commit_valid),
      .commit_index,
      .commit_writer(fp_retire_valid)
  );
  for (genvar s = 0; s < NumSlots; s++) begin : g_allocation_payload
    wire [QBits-1:0] source_index = deq_index[s];
    assign allocation_retire_data[s] = RetireDataBits'(compact_retire_uop(
        allocation[s].uop, uoq_tage_meta[source_index]
    ));
    always_comb begin
      allocation[s] = '0;
      allocation[s].uop = uoq_uops[source_index];
      allocation[s].op1 = uoq_op1[source_index];
      allocation[s].op2 = uoq_op2[source_index];
      allocation[s].pr1 = uoq_pr1[source_index];
      allocation[s].pr2 = uoq_pr2[source_index];
      allocation[s].prd = uoq_prd[source_index];
      allocation[s].prs = uoq_prs[source_index];
      allocation[s].dest = rob_alloc[s];
      allocation[s].generation = rob_next_generation[rob_alloc[s]];
      // Register renaming carries FP data dependencies; no serialization-only
      // completion dependency is needed by arithmetic or floating-point stores.
      for (int d = 0; d < NumDependencies; d++) begin
        allocation[s].dep_valid[d] = 1'b0;
        allocation[s].dep_tag[d] = '0;
        allocation[s].dep_generation[d] = '0;
      end
    end
  end
  if (BankRetireData) begin : g_retire_banks
    // The first RetireBanks positions visit each bank once. Choose its row
    // before the data read. Only the final lookahead can revisit the head bank.
    localparam int Rows = ROB_SIZE / RetireBanks;
    localparam int RowBits = rapt_pkg::index_bits(Rows);
    wire [RowBits-1:0] head_row = RowBits'(int'(rob_head) / RetireBanks);
    wire [RowBits-1:0] next_row = RowBits'((int'(head_row) + 1) % Rows);
    retire_data_t bank_row_lo[RetireBanks];
    retire_data_t bank_row_hi[RetireBanks];
    for (genvar c = 0; c <= CommitWidth; c++) begin : g_select_bank
      assign retire_read_data[c] = c == RetireBanks
          ? bank_row_hi[int'(retire_read_index[c])%RetireBanks]
          : bank_row_lo[int'(retire_read_index[c])%RetireBanks];
    end
    for (genvar b = 0; b < RetireBanks; b++) begin : g_bank
      retire_data_t data[Rows];
      logic write_valid;
      logic [RowBits-1:0] write_row;
      retire_data_t write_data;
`ifdef RAPT_SVA_ACTIVE
      logic [NumSlots-1:0] writers;
      for (genvar s = 0; s < NumSlots; s++) begin : g_writer
        assign writers[s] = deq_fire[s] && int'(rob_alloc[s]) % RetireBanks == b;
      end
      `RAPT_SVA(clock, reset, ROB_RETIRE_BANK_ONE_WRITER, $onehot0(writers))
`endif
      always_comb begin
        write_valid = 1'b0;
        write_row   = '0;
        write_data  = '0;
        for (int s = 0; s < NumSlots; s++) begin
          // rob_alloc is derived only from the registered tail. Admission
          // qualifies the write without entering its address or data mux.
          if (int'(rob_alloc[s]) % RetireBanks == b) begin
            write_row   = RowBits'(int'(rob_alloc[s]) / RetireBanks);
            write_data  = allocation_retire_data[s];
            write_valid = deq_fire[s];
          end
        end
      end
      always_ff @(posedge clock) if (write_valid) data[write_row] <= write_data;
      wire wrapped = b < int'(rob_head) % RetireBanks;
      assign bank_row_lo[b] = data[wrapped ? next_row : head_row];
      assign bank_row_hi[b] = data[next_row];
    end
  end
`ifdef SYNTHESIS
  if (BankRetireData) begin : g_retire_shadow_unused
    for (genvar e = 0; e < ROB_SIZE; e++) assign retire_data[e] = '0;
  end
`endif
  always_ff @(posedge clock) begin
    for (int s = 0; s < NumSlots; s++)
    if (deq_fire[s] && admission_serial[s]) begin
      serial_imm <= allocation[s].uop.imm[11:0];
      serial_keep_fetch_q <= allocation[s].uop.execute.sys.kind == rapt_pkg::SYS_FENCE
          || ((|allocation[s].uop.execute.sys.csr_csw)
              && (rapt_pkg::local_trap_csr(allocation[s].uop.imm[11:0])
                  || (!allocation[s].uop.execute.sys.csr_csw[0]
                      && allocation[s].uop.imm[16:12] == 0)));
    end
  end
  // Serial admission gives the vector instruction exclusive ownership until commit.
  // Its register/CSR results are visible before the next allocation.
  logic serial_vector_q;
`ifdef RAPT_V_EXTENSION
  localparam bit StandardUop = ($bits(UopT) == $bits(rapt_pkg::uop_t));
  if (StandardUop) begin : g_serial_vector
    always_ff @(posedge clock) begin
      if (deq_fire[0] && admission_serial[0]) serial_vector_q <= allocation[0].uop.execute.vector;
    end
  end else begin : g_no_serial_vector
    assign serial_vector_q = 1'b0;
  end
`else
  assign serial_vector_q = 1'b0;
`endif
  wire serial_restart = debug.step || !(serial_vector_q || serial_keep_fetch_q);
  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_serial_imm_contract
`ifdef RAPT_SVA_ACTIVE
    wire serial_owner_active = rob_entry_busy[e] && rob_serializing[e];
    wire serial_immediate_matches = serial_imm == retire_imm_shadow[e];
`endif
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_SERIAL_IMMEDIATE, serial_owner_active,
                    serial_immediate_matches)
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_spill_route
    always_comb begin
      spill_read_index[s] = '0;
      spill_release_valid[s] = 1'b0;
      spill_release_index[s] = '0;
      if (!DirectDispatch && selected_active[s]) begin
        spill_read_index[s] = active_meta[active_slot[s]].spill;
        if (active_endpoint_fire[active_slot[s]]) begin
          spill_release_valid[s] = 1'b1;
          spill_release_index[s] = active_meta[active_slot[s]].spill;
        end
      end
    end
  end
  SlotT dispatch_raw[NumSlots];
  for (genvar s = 0; s < NumSlots; s++) begin : g_dispatch
    always_comb begin
      dispatch_raw[s] = '0;
      if (DirectDispatch) begin
        if (selected_valid[s]) dispatch_raw[s] = allocation[s];
      end else if (selected_active[s]) begin
        dispatch_raw[s].uop = RegisteredDispatchPayload ? candidate_uop[active_slot[s]]
            : spill_read_uop[s];
        dispatch_raw[s].op1 = XLEN'(spill_read_op1[s]);
        dispatch_raw[s].op2 = XLEN'(spill_read_op2[s]);
        dispatch_raw[s].pr1 = spill_read_pr1[s];
        dispatch_raw[s].pr2 = spill_read_pr2[s];
        dispatch_raw[s].prd = active_meta[active_slot[s]].prd;
        dispatch_raw[s].prs = active_meta[active_slot[s]].prs;
        dispatch_raw[s].dest = active_dispatch_index[active_slot[s]];
        dispatch_raw[s].generation = active_meta[active_slot[s]].generation;
        for (int d = 0; d < NumDependencies; d++) begin
          dispatch_raw[s].dep_valid[d] = 1'b0;
          dispatch_raw[s].dep_tag[d] = '0;
          dispatch_raw[s].dep_generation[d] = '0;
        end
      end
      // Prediction target is consumed on RNU->UOQ acceptance and kept by
      // checkpoint ID. No execution queue needs an XLEN-wide copy.
      dispatch_raw[s].uop.execute.branch.predicted_taken = 1'b0;
    end
    // Late operand read. Each register source reads the PRF once, on its
    // dispatch lane. The PRF is written from the same accepted wake edge, so a
    // result published this cycle is merged combinationally; later results
    // are captured by the destination queue's resident snoop.
    assign exu_prf.pr1[s] = dispatch_raw[s].pr1;
    assign exu_prf.pr2[s] = dispatch_raw[s].pr2;
    wire [31:0] fp_inst = rapt_pkg::fp_instruction(
        dispatch_raw[s].uop.execute.memory.load,
        dispatch_raw[s].uop.execute.memory.store,
        dispatch_raw[s].uop.imm
    );
    assign fp_used[s] = rapt_pkg::fp_sources(
        dispatch_raw[s].uop.execute.fp.valid, dispatch_raw[s].uop.execute.fp.op, fp_inst
    );
    always_comb begin
      automatic logic [PLEN-1:0] pr1, pr2;
      pr1 = dispatch_raw[s].pr1;
      pr2 = dispatch_raw[s].pr2;
      dispatch[s] = dispatch_raw[s];
      if (TagOnlyDispatch) begin
        // Tag-only dispatch: execution units read PRF post-issue and derive
        // constant operands from the 2-bit/1-bit selector carried in op1/op2.
        dispatch[s].op1 = XLEN'(dispatch_raw[s].op1[1:0]);
        dispatch[s].op2 = XLEN'(dispatch_raw[s].op2[0]);
        // The FEU reads all three physical sources after issue. Only the IOQ
        // captures FLEN data at dispatch, for its rs2 store operand.
        dispatch[s].fp_value = {64'd0, fp_value[s][1], 64'd0};
        dispatch[s].fp_tag = fp_wait[s];
        dispatch[s].stable_op1 = '0;
        dispatch[s].stable_op1_valid = 1'b0;
        if (pr1 != '0 && (wb_hit(pr1) || exu_prf.pv1_valid[s])) dispatch[s].pr1 = '0;
        if (pr2 != '0 && (wb_hit(pr2) || exu_prf.pv2_valid[s])) dispatch[s].pr2 = '0;
      end else begin
        if (DerivedConstants) begin
          dispatch[s].op1 = rapt_pkg::derive_op1(
            dispatch_raw[s].op1,
            dispatch_raw[s].uop.pc,
            dispatch_raw[s].uop.imm,
            dispatch_raw[s].uop.imm[16:12]
          );
          dispatch[s].op2 = rapt_pkg::derive_op2(dispatch_raw[s].op2, dispatch_raw[s].uop.imm);
        end
        dispatch[s].fp_value = fp_value[s];
        dispatch[s].fp_tag = fp_wait[s];
        dispatch[s].stable_op1 = pr1 == '0 ? dispatch[s].op1 : exu_prf.pv1[s];
        dispatch[s].stable_op1_valid = pr1 == '0 || exu_prf.pv1_valid[s];
        if (pr1 != '0) begin
          dispatch[s].op1 = wb_val(pr1, exu_prf.pv1[s]);
          if (wb_hit(pr1) || exu_prf.pv1_valid[s]) dispatch[s].pr1 = '0;
        end
        if (pr2 != '0) begin
          dispatch[s].op2 = wb_val(pr2, exu_prf.pv2[s]);
          if (wb_hit(pr2) || exu_prf.pv2_valid[s]) dispatch[s].pr2 = '0;
        end
      end
    end
    if (!DirectDispatch) begin : g_window_select_sva
`ifdef RAPT_SVA_ACTIVE
      localparam int ScanBits = rapt_pkg::index_bits(ScanEntries);
      wire sva_rst = reset || flush_pipe;
      wire valid_select = selected_in_range[s]
          && !dispatch_from_allocation[ScanBits'(selected_candidate[s])];
      wire prefetch_check = RegisteredDispatchPayload && selected_valid[s];
      wire prefetch_ok = valid_select && candidate_uop[active_slot[s]] == spill_read_uop[s];
`endif
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_SELECT_ACTIVE, selected_valid[s], valid_select)
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_PREFETCH_PAYLOAD_IDENTITY, prefetch_check, prefetch_ok)
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_RESIDENT_HAS_SPILL, selected_active[s],
                      spill_read_valid[s])
    end
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_allocate
    assign deq_index[s] = QBits'(s);
    assign rob_alloc[s] = RBits'((int'(rob_tail) + s) % ROB_SIZE);
    assign admission_present[s] = uoq_valid[deq_index[s]];
    assign admission_rob_available[s] = !rob_entry_busy[rob_alloc[s]] && fp_allocate_ready[s];
    assign admission_serial[s] = serializing(uoq_uops[deq_index[s]]);
    assign spill_allocate_valid[s] = !DirectDispatch && admission_eligible[s]
        && !allocation_zero_elim[s] && spill_allocate_ready[s];
    always_comb begin
      spill_allocate_uop[s] = allocation[s].uop;
      spill_allocate_uop[s].execute.branch.predicted_taken = 1'b0;
    end
    assign spill_allocate_op1[s] = SpillXlen'(allocation[s].op1);
    assign spill_allocate_op2[s] = SpillXlen'(allocation[s].op2);
    assign spill_allocate_pr1[s] = allocation[s].pr1;
    assign spill_allocate_pr2[s] = allocation[s].pr2;
    assign allocation_endpoint_ready[s] = allocation_zero_elim[s]
        || (DirectDispatch ? candidate_ready[s] : spill_allocate_ready[s]);
  end
  if (DirectRenameInput && RenameWidth == NumSlots) begin : g_direct_enqueue
    for (genvar s = 0; s < RenameWidth; s++) begin : g_lane
      assign rnu_rou.ready[s] = deq_fire[s];
      assign enq_fire[s] = deq_fire[s];
    end
  end else begin : g_skid_enqueue
    for (genvar s = 0; s < RenameWidth; s++) begin : g_enqueue
      // Allocation reads only registered payload; complete drain permits refill.
      if (s == 0) begin : g_first
        assign rnu_rou.ready[s] = skid_replace && !reset && !flush_pipe
            && !debug_halt && !recovery_pending && !debug_step_issued_q;
      end else begin : g_prefix
        assign rnu_rou.ready[s] = enq_fire[s-1] && !debug.step;
      end
      assign enq_fire[s] = rnu_rou.valid[s] && rnu_rou.ready[s];
    end
  end
  always_comb begin
    enqueue_count = 0;
    for (int s = 0; s < RenameWidth; s++) enqueue_count += int'(enq_fire[s]);
  end
  // Any-port tag match (zero tag never matches).
  function automatic logic wb_hit(input logic [PLEN-1:0] pr);
    wb_hit = 1'b0;
    for (int p = 0; p < NWB; p++) begin
      wb_hit |= (pr != '0) && wb_valid_v[p] && (wb_prd_v[p] == pr);
    end
  endfunction

  // First-match value in port order (reverse loop: slot 0 wins). Rename
  // permits one live producer per nonzero tag (ROU_WAKE_TAG_UNIQUE), but the
  // priority mux maps better than an AND-OR here (W4 RV64 OOC: +450 LUTs, -0.8 ns).
  function automatic logic [XLEN-1:0] wb_val(input logic [PLEN-1:0] pr,
                                             input logic [XLEN-1:0] dflt);
    localparam int PortBits = NWB > 1 ? $clog2(NWB) : 1;
    logic [PortBits-1:0] index;
    logic found;
    index = '0;
    found = 1'b0;
    for (int p = NWB - 1; p >= 0; p--) begin
      if ((pr != '0) && wb_valid_v[p] && (wb_prd_v[p] == pr)) begin
        index = PortBits'(p);
        found = 1'b1;
      end
    end
    return found ? wb_res_v[index] : dflt;
  endfunction

  for (genvar a = 0; a < NWB; a++) begin : g_wake_tag_unique
    for (genvar b = a + 1; b < NWB; b++) begin : g_pair
      `RAPT_SVA(
          clock, reset, ROU_WAKE_TAG_UNIQUE,
          !(wb_valid_v[a] && wb_valid_v[b] && wb_prd_v[a] != '0 && wb_prd_v[a] == wb_prd_v[b]))
    end
  end





  assign skid_count_next = DirectRenameInput
      ? '0 : SkidCountBits'(int'(skid_count) - dispatch_count + enqueue_count);
  always_ff @(posedge clock) begin
    if (reset || flush_pipe) begin
      skid_count <= '0;
      skid_start <= '0;
      skid_valid <= '0;
      serialize_in_flight <= 1'b0;
    end else begin
      if (!DirectRenameInput) begin
        skid_count <= skid_count_next;
        for (int s = 0; s < RenameWidth; s++) skid_valid[s] <= int'(skid_count_next) > s;
        if (skid_replace) begin
          skid_start <= '0;
        end else begin
          skid_start <= SkidCountBits'(int'(skid_start) + dispatch_count);
        end
      end
      if (serialize_in_flight && (rob_empty || commit_fire[0])) serialize_in_flight <= 1'b0;
      for (int s = 0; s < NumSlots; s++)
      if (deq_fire[s] && admission_serial[s]) serialize_in_flight <= 1'b1;
    end
  end
  always_ff @(posedge clock) begin
    begin
      for (int p = 0; p < NumCompletions; p++)
      if (completion_valid[p] && completion[p].updates.system_state && completion[p].csr_wen)
        csr_wdata_q <= completion[p].csr_wdata;
    end
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_prediction_index
    assign prediction_index[NumCompletions+s] = uoq_checkpoint[deq_index[s]];
  end
  logic prediction_write[RenameWidth];
  for (genvar s = 0; s < RenameWidth; s++) begin : g_prediction_write
    assign prediction_write[s] = enq_fire[s] && rnu_rou.checkpoint_valid[s]
        && int'(rnu_rou.checkpoint[s]) < CheckpointEntries;
  end
  localparam bit BankPredictions = `RAPT_FPGA_LUTRAM && RenameWidth > 1;
  if (BankPredictions) begin : g_prediction_banks
    // A rename lane owns one write port. Each checkpoint records which lane
    // last wrote it, so each completion reads single-writer distributed RAMs.
    localparam int WriterBits = rapt_pkg::index_bits(RenameWidth);
    logic [WriterBits-1:0] writer[CheckpointEntries];
    prediction_t bank_read[PredictionReads][RenameWidth];
    for (genvar s = 0; s < RenameWidth; s++) begin : g_bank
      prediction_t words[CheckpointEntries];
      always_ff @(posedge clock) begin
        if (prediction_write[s])
          words[rnu_rou.checkpoint[s]] <= {
            rnu_rou.slot[s].pnpc[PcW-1:1], rnu_rou.slot[s].uop.execute.branch.predicted_taken
          };
      end
      for (genvar r = 0; r < PredictionReads; r++)
        assign bank_read[r][s] = words[prediction_index[r]];
    end
    always_ff @(posedge clock) begin
      for (int s = 0; s < RenameWidth; s++)
      if (prediction_write[s]) writer[rnu_rou.checkpoint[s]] <= WriterBits'(s);
    end
    for (genvar r = 0; r < PredictionReads; r++) begin : g_read
      assign prediction[r] = bank_read[r][writer[prediction_index[r]]];
    end
  end

  // The ASIC file also supplies the independent reference for FPGA simulations.
`ifdef SYNTHESIS
  localparam bit PredictionFlops = !BankPredictions;
`else
  localparam bit PredictionFlops = 1'b1;
`endif
  logic [PcW-1:1] predicted_npc[CheckpointEntries];
  logic predicted_taken[CheckpointEntries];
  if (PredictionFlops) begin : g_prediction_flops
    always_ff @(posedge clock) begin
      for (int s = 0; s < RenameWidth; s++) begin
        if (prediction_write[s]) begin
          predicted_npc[rnu_rou.checkpoint[s]] <= rnu_rou.slot[s].pnpc[PcW-1:1];
          predicted_taken[rnu_rou.checkpoint[s]]
              <= rnu_rou.slot[s].uop.execute.branch.predicted_taken;
        end
      end
    end
  end
  for (genvar r = 0; r < PredictionReads; r++) begin : g_prediction_read
    wire [CheckpointBits-1:0] id = prediction_index[r];
    if (!BankPredictions) assign prediction[r] = {predicted_npc[id], predicted_taken[id]};
`ifdef RAPT_SVA_ACTIVE
    wire read_matches = prediction[r] === {predicted_npc[id], predicted_taken[id]};
    `RAPT_SVA(clock, reset, ROB_CHECKPOINT_PREDICTION_EQUIVALENT, read_matches)
`endif
  end
  // Parallel oldest-exception selection:
  // Any existing or completing ROB owner is strictly older than newly
  // allocated slots (at rob_tail), and deq_fire[0..NumSlots-1] are already
  // in program order. This collapses the 10-deep serial age chain to 1 level.
  logic [NumCompletions:0] exc_cand_valid;
  logic [RBits-1:0] exc_cand_owner[NumCompletions+1];
  logic [5:0] exc_cand_cause[NumCompletions+1];
  logic [XLEN-1:0] exc_cand_tval[NumCompletions+1];
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] exc_cand_gpaddr[NumCompletions+1];
  logic exc_cand_gptw[NumCompletions+1];
  logic exc_cand_explicit_guest[NumCompletions+1];
`endif
  logic [NumCompletions:0] exc_cand_win;
  always_comb begin
    exc_cand_valid[0] = oldest_exception_valid
        && !(fast_rewind_fire && rob_younger[oldest_exception_owner]);
    exc_cand_owner[0] = oldest_exception_owner;
    exc_cand_cause[0] = oldest_exception_cause;
    exc_cand_tval[0]  = oldest_exception_tval;
`ifdef RAPT_H_EXTENSION
    exc_cand_gpaddr[0] = oldest_exception_gpaddr;
    exc_cand_gptw[0] = oldest_exception_gptw;
    exc_cand_explicit_guest[0] = oldest_exception_explicit_guest;
`endif
    for (int p = 0; p < NumCompletions; p++) begin
      exc_cand_valid[p+1] = completion_valid[p] && completion[p].updates.exception
          && completion[p].trap
          && !(fast_rewind_fire && rob_younger[completion[p].dest]);
      exc_cand_owner[p+1] = completion[p].dest;
      exc_cand_cause[p+1] = completion[p].cause;
      exc_cand_tval[p+1]  = completion[p].tval;
`ifdef RAPT_H_EXTENSION
      if (completion[p].cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT)) begin
        exc_cand_gpaddr[p+1] = ifetch_gpf_gpa_i;
        exc_cand_gptw[p+1] = ifetch_gpf_ptw_i;
        exc_cand_explicit_guest[p+1] = 1'b0;
      end else begin
        exc_cand_gpaddr[p+1] = completion[p].result[XLEN-3:0];
        exc_cand_gptw[p+1] = completion[p].result[XLEN-2];
        exc_cand_explicit_guest[p+1] = (p == int'(Cfg.integer_system_port))
            && is_hmem_trap_cause(completion[p].cause) && completion[p].result[XLEN-1];
      end
`endif
    end
    // Parallel pairwise oldest-win (higher index breaks same-owner tie, matching
    // completion-updates-existing priority).
    for (int i = 0; i <= NumCompletions; i++) begin
      automatic logic beaten;
      beaten = 1'b0;
      for (int j = 0; j <= NumCompletions; j++) begin
        if (i != j && exc_cand_valid[j]) begin
          if (older_rob_owner(
                  exc_cand_owner[j], exc_cand_owner[i]
              ) || (exc_cand_owner[j] == exc_cand_owner[i] && j > i)) begin
            beaten = 1'b1;
          end
        end
      end
      exc_cand_win[i] = exc_cand_valid[i] && !beaten;
    end
  end

  always_comb begin
    automatic logic alloc_trap_found;
    exception_next_valid = |exc_cand_valid;
    exception_next_owner = oldest_exception_owner;
    exception_next_cause = oldest_exception_cause;
    exception_next_tval  = oldest_exception_tval;
`ifdef RAPT_H_EXTENSION
    exception_next_gpaddr = oldest_exception_gpaddr;
    exception_next_gptw = oldest_exception_gptw;
    exception_next_explicit_guest = oldest_exception_explicit_guest;
`endif
    if (|exc_cand_valid) begin
      exception_next_owner = '0;
      exception_next_cause = '0;
      exception_next_tval  = '0;
`ifdef RAPT_H_EXTENSION
      exception_next_gpaddr = '0;
      exception_next_gptw = 1'b0;
      exception_next_explicit_guest = 1'b0;
`endif
      for (int i = 0; i <= NumCompletions; i++) begin
        if (exc_cand_win[i]) begin
          exception_next_owner = exc_cand_owner[i];
          exception_next_cause = exc_cand_cause[i];
          exception_next_tval  = exc_cand_tval[i];
`ifdef RAPT_H_EXTENSION
          exception_next_gpaddr = exc_cand_gpaddr[i];
          exception_next_gptw = exc_cand_gptw[i];
          exception_next_explicit_guest = exc_cand_explicit_guest[i];
`endif
        end
      end
    end else begin
      alloc_trap_found = 1'b0;
      for (int s = 0; s < NumSlots; s++) begin
        if (!alloc_trap_found && deq_fire[s] && allocation[s].uop.trap) begin
          alloc_trap_found = 1'b1;
          exception_next_valid = 1'b1;
          exception_next_owner = rob_alloc[s];
          exception_next_cause = allocation[s].uop.cause;
          exception_next_tval  = `RAPT_UOP_TVAL(XLEN, allocation[s].uop);
`ifdef RAPT_H_EXTENSION
          exception_next_gpaddr =
              (allocation[s].uop.cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT))
              ? ifetch_gpf_gpa_i : '0;
          exception_next_gptw =
              (allocation[s].uop.cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT))
              && ifetch_gpf_ptw_i;
          exception_next_explicit_guest = 1'b0;
`endif
        end
      end
    end
  end
  always_ff @(posedge clock) begin
    // Only valid publishes the exception payload; cancellation wins last.
    oldest_exception_valid <= exception_next_valid;
    oldest_exception_owner <= exception_next_owner;
    oldest_exception_cause <= exception_next_cause;
    oldest_exception_tval  <= exception_next_tval;
`ifdef RAPT_H_EXTENSION
    oldest_exception_gpaddr <= exception_next_gpaddr;
    oldest_exception_gptw <= exception_next_gptw;
    oldest_exception_explicit_guest <= exception_next_explicit_guest;
`endif
    if (reset || flush_pipe) oldest_exception_valid <= 1'b0;
  end
  always_ff @(posedge clock) begin
    begin
      for (int p = 0; p < NumCompletions; p++)
      if (completion_valid[p] && completion[p].dest == h0 && head_cbo)
        cbo_block_q <= completion[p].sq_waddr[XLEN-1:6];
    end
  end
  // Capture a group when empty or after complete allocation unless
  // DirectRenameInput feeds the registered rename_pipe directly.
  if (DirectRenameInput && RenameWidth == NumSlots) begin : g_direct_input
    for (genvar s = 0; s < RenameWidth; s++) begin : g_unused_skid
      assign skid_slot[s] = '0;
      assign skid_checkpoint_valid[s] = 1'b0;
      assign skid_checkpoint[s] = '0;
    end
    for (genvar s = 0; s < IIQ_SIZE; s++) begin : g_allocation_input
      if (s < RenameWidth) begin : g_lane
        assign uoq_valid[s] = rnu_rou.valid[s] && !debug_step_issued_q
            && (s == 0 || !debug.step);
        assign uoq_uops[s] = without_prediction(rnu_rou.slot[s].uop);
        assign uoq_tage_meta[s] = rnu_rou.slot[s].tage_meta;
        assign uoq_pr1[s] = rnu_rou.slot[s].pr1;
        assign uoq_pr2[s] = rnu_rou.slot[s].pr2;
        assign uoq_prd[s] = rnu_rou.slot[s].prd;
        assign uoq_prs[s] = rnu_rou.slot[s].prs;
        assign uoq_op1[s] = rnu_rou.slot[s].op1;
        assign uoq_op2[s] = rnu_rou.slot[s].op2;
        assign uoq_checkpoint_valid[s] = rnu_rou.checkpoint_valid[s];
        assign uoq_checkpoint[s] = rnu_rou.checkpoint[s];
      end else begin : g_unused
        assign uoq_valid[s] = 1'b0;
        assign uoq_uops[s] = '0;
        assign uoq_tage_meta[s] = '0;
        assign uoq_pr1[s] = '0;
        assign uoq_pr2[s] = '0;
        assign uoq_prd[s] = '0;
        assign uoq_prs[s] = '0;
        assign uoq_op1[s] = '0;
        assign uoq_op2[s] = '0;
        assign uoq_checkpoint_valid[s] = 1'b0;
        assign uoq_checkpoint[s] = '0;
      end
    end
  end else begin : g_skid_input
    for (genvar s = 0; s < RenameWidth; s++) begin : g_skid_storage
      always_ff @(posedge clock) begin
        if (skid_replace) begin
          skid_slot[s] <= rnu_rou.slot[s];
          skid_slot[s].uop <= without_prediction(rnu_rou.slot[s].uop);
          skid_slot[s].pnpc <= '0;
          skid_checkpoint_valid[s] <= rnu_rou.checkpoint_valid[s];
          skid_checkpoint[s] <= rnu_rou.checkpoint[s];
        end
      end
    end
    // These views retain the allocation interface; they contain no UOQ storage.
    for (genvar s = 0; s < IIQ_SIZE; s++) begin : g_allocation_input
      if (s < RenameWidth) begin : g_lane
        wire [SkidIndexBits-1:0] held_index = SkidIndexBits'(int'(skid_start) + s);
        assign uoq_valid[s] = skid_valid[s];
        `RAPT_SVA(clock, reset || flush_pipe, ROU_SKID_VALID_COUNT,
                  skid_valid[s] == (int'(skid_count) > s))
        assign uoq_uops[s] = without_prediction(skid_slot[held_index].uop);
        assign uoq_tage_meta[s] = skid_slot[held_index].tage_meta;
        assign uoq_pr1[s] = skid_slot[held_index].pr1;
        assign uoq_pr2[s] = skid_slot[held_index].pr2;
        assign uoq_prd[s] = skid_slot[held_index].prd;
        assign uoq_prs[s] = skid_slot[held_index].prs;
        assign uoq_op1[s] = skid_slot[held_index].op1;
        assign uoq_op2[s] = skid_slot[held_index].op2;
        assign uoq_checkpoint_valid[s] = skid_checkpoint_valid[held_index];
        assign uoq_checkpoint[s] = skid_checkpoint[held_index];
      end else begin : g_unused
        assign uoq_valid[s] = 1'b0;
        assign uoq_uops[s] = '0;
        assign uoq_tage_meta[s] = '0;
        assign uoq_pr1[s] = '0;
        assign uoq_pr2[s] = '0;
        assign uoq_prd[s] = '0;
        assign uoq_prs[s] = '0;
        assign uoq_op1[s] = '0;
        assign uoq_op2[s] = '0;
        assign uoq_checkpoint_valid[s] = 1'b0;
        assign uoq_checkpoint[s] = '0;
      end
    end
  end
`ifdef RAPT_SVA_ACTIVE
  wire skid_window_in_range = skid_count == 0 || int'(skid_start) + int'(skid_count) <= RenameWidth;
  `RAPT_SVA(clock, reset || flush_pipe, ROU_SKID_CAPACITY, skid_window_in_range)
  // A full-range count needs no redundant bound check (for example width 1).
  if (RenameWidth + 1 < 2 ** SkidCountBits) begin : g_skid_count_contract
    `RAPT_SVA(clock, reset || flush_pipe, ROU_SKID_COUNT, int'(skid_count) <= RenameWidth)
  end
`endif
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROU_SKID_RECOVERY_HOLD, recovery_pending,
                  dispatch_count == 0 && enqueue_count == 0)
  // Retirement scans a contiguous prefix with explicit scalar-effect budgets.
  assign rob_head_next = RBits'((int'(rob_head) + commit_count) % ROB_SIZE);
  // Predict the next retirement window at this edge. Completion and retirement
  // use the same state priority as the ROB; no extra commit cycle is introduced.
  logic [CommitWidth-1:0] window_wb, window_store, window_drain, window_branch, window_ras_op;
  logic [CommitWidth-1:0] window_special, window_mispredict, window_bpu_mispredict, window_eligible;
  logic [CommitWidth-1:0] prefix_ready_q, prefix_store_q, prefix_drain_q;
  logic [CommitWidth-1:0] window_flush;
  logic [3:0] flush_on_grant_q;
  retire_flags_t allocation_flags[NumSlots];
  for (genvar s = 0; s < NumSlots; s++) begin : g_allocation_flags
    wire rapt_pkg::system_kind_t kind = allocation[s].uop.execute.sys.kind;
    always_comb begin
      allocation_flags[s] = '0;
      allocation_flags[s].state = allocation_zero_elim[s] ? rapt_pkg::ROB_WB
          : (DirectDispatch ? rapt_pkg::ROB_EX : rapt_pkg::ROB_DP);
      allocation_flags[s].trap = allocation[s].uop.trap;
      allocation_flags[s].wen = allocation[s].uop.execute.memory.store;
      allocation_flags[s].control_flow = control_flow(allocation[s].uop);
      allocation_flags[s].ras_op = allocation[s].uop.execute.branch.ras.push
          || allocation[s].uop.execute.branch.ras.pop;
      allocation_flags[s].serializing = serializing(allocation[s].uop);
      allocation_flags[s].atomic = allocation[s].uop.execute.memory.atomic;
      allocation_flags[s].drains_sq = drains_sq_before_commit(allocation[s].uop);
      allocation_flags[s].cbo = kind inside {
        rapt_pkg::SYS_CBO_CLEAN, rapt_pkg::SYS_CBO_INVAL, rapt_pkg::SYS_CBO_ZERO
      };
      allocation_flags[s].fence_time = allocation[s].uop.execute.sys.fence
          && !allocation_flags[s].cbo;
      allocation_flags[s].cbo_inval = kind == rapt_pkg::SYS_CBO_INVAL;
      allocation_flags[s].fence_i_kind = kind == rapt_pkg::SYS_FENCE_I;
    end
  end

  // A window of 2*CommitWidth consecutive entries visits each bank at most once.
  // Its row addresses depend only on the registered head, even across wraparound.
  localparam int WindowSize  = 2 * CommitWidth;
  localparam int WindowBanks = 1 << $clog2(WindowSize);
  retire_flags_t base_head[CommitWidth];
  if (ROB_SIZE % WindowBanks == 0) begin : g_window_banks
    localparam int Rows = ROB_SIZE / WindowBanks;
    localparam int RowBits = rapt_pkg::index_bits(Rows);
    wire [RowBits-1:0] head_row = RowBits'(int'(rob_head) / WindowBanks);
    wire [RowBits-1:0] next_row = RowBits'((int'(head_row) + 1) % Rows);
    retire_flags_t bank_data[WindowBanks];
    for (genvar b = 0; b < WindowBanks; b++) begin : g_bank
      retire_flags_t rows[Rows];
      for (genvar r = 0; r < Rows; r++) assign rows[r] = registered_flags[r*WindowBanks+b];
      wire wrapped = b < int'(rob_head) % WindowBanks;
      assign bank_data[b] = rows[wrapped?next_row : head_row];
    end
    for (genvar c = 0; c < CommitWidth; c++) begin : g_read
      wire [$clog2(WindowBanks)-1:0] bank = $clog2(WindowBanks)'(int'(rob_head_next) + c);
      assign base_head[c] = bank_data[bank];
    end
  end else begin : g_window_wrap
    // A short or uneven ring can revisit a bank before the end of the window.
    retire_flags_t window[WindowSize];
    for (genvar w = 0; w < WindowSize; w++) begin : g_read
      wire [RBits-1:0] index = RBits'((int'(rob_head) + w) % ROB_SIZE);
      assign window[w] = registered_flags[index];
    end
    for (genvar c = 0; c < CommitWidth; c++) begin : g_select
      retire_flags_t candidates[CommitWidth+1];
      for (genvar k = 0; k <= CommitWidth; k++) assign candidates[k] = window[k+c];
      assign base_head[c] = candidates[commit_count];
    end
  end
  for (genvar c = 0; c < CommitWidth; c++) begin : g_head_state
    wire [RBits-1:0] next_index = RBits'((int'(rob_head_next) + c) % ROB_SIZE);
    always_comb begin
      next_head[c] = base_head[c];
      for (int s = 0; s < NumSlots; s++)
      if (deq_fire[s] && rob_alloc[s] == next_index) next_head[c] = allocation_flags[s];
      if (!DirectDispatch) begin
        for (int s = 0; s < ActiveSteerCandidates; s++)
        if (active_endpoint_fire[s] && active_dispatch_index[s] == next_index)
          next_head[c].state = rapt_pkg::ROB_EX;
      end
      for (int p = 0; p < NumCompletions; p++) begin
        if (completion_valid[p] && completion[p].dest == next_index) begin
          next_head[c].state = rapt_pkg::ROB_WB;
          if (ControlFlowPorts[p] && completion[p].updates.control_flow) begin
            next_head[c].mispredict = completion_mispredict[p];
            next_head[c].bpu_mispredict = completion_mispredict[p];
          end
          if (completion[p].updates.memory)
            next_head[c].wen = completion[p].wen && !completion[p].trap;
          if (completion[p].updates.exception) next_head[c].trap = completion[p].trap;
`ifndef SYNTHESIS
          next_head[c].difftest_skip = completion[p].difftest_skip;
`endif
        end
      end
      for (int k = 0; k < CommitWidth; k++) begin
        if (commit_fire[k] && commit_index[k] == next_index) begin
          next_head[c].state = rapt_pkg::ROB_CM;
          next_head[c].trap = 1'b0;
          next_head[c].wen = 1'b0;
          next_head[c].bpu_mispredict = 1'b0;
        end
      end
      if (fast_rewind_fire && next_index == recovery_owner) next_head[c].mispredict = 1'b0;
      if (fast_rewind_fire && rob_younger[next_index]) begin
        next_head[c].state = rapt_pkg::ROB_CM;
        next_head[c].trap = 1'b0;
        next_head[c].wen = 1'b0;
        next_head[c].mispredict = 1'b0;
        next_head[c].bpu_mispredict = 1'b0;
      end
      if (reset || flush_pipe) begin
        next_head[c].state = rapt_pkg::ROB_CM;
        next_head[c].bpu_mispredict = 1'b0;
      end
    end
`ifdef SYNTHESIS
    wire special_non_trap_next = next_head[c].atomic;
`else
    wire special_non_trap_next = next_head[c].atomic || next_head[c].difftest_skip;
`endif
    assign window_wb[c] = next_head[c].state == rapt_pkg::ROB_WB;
    assign window_store[c] = next_head[c].wen;
    assign window_drain[c] = next_head[c].drains_sq;
    assign window_branch[c] = next_head[c].control_flow;
    assign window_ras_op[c] = next_head[c].ras_op;
    assign window_special[c] = next_head[c].trap || special_non_trap_next;
    assign window_mispredict[c] = next_head[c].mispredict;
    assign window_bpu_mispredict[c] = next_head[c].bpu_mispredict;
    wire retiring_branch = window_branch[c] && window_mispredict[c];
    if (c == 0) begin : g_first
      assign window_flush[c] = retiring_branch || next_head[c].trap
          || next_head[c].atomic || (next_head[c].serializing && serial_restart);
      assign window_eligible[c] = window_wb[c];
    end else begin : g_later
      wire earlier_stores_full = $countones(window_store[c-1:0]) >= StoreMarks;
      wire earlier_branches_full = $countones(window_branch[c-1:0]) >= BranchMarks;
      wire earlier_branch = |window_branch[c-1:0];
      wire earlier_bpu_mispredict = (BranchMarks > 1)
          && |(window_branch[c-1:0] & window_bpu_mispredict[c-1:0]);
      wire earlier_ras_op = (BranchMarks > 1) && |window_ras_op[c-1:0];
      wire branch_mispred_conflict = (BranchMarks > 1) && earlier_branch
          && (window_mispredict[c] || window_bpu_mispredict[c] || earlier_bpu_mispredict);
      assign window_flush[c] = retiring_branch;
      assign window_eligible[c] = window_wb[c] && !window_special[c] && !window_special[c-1]
          && !window_mispredict[c-1] && !(window_store[c] && earlier_stores_full)
          && !(window_branch[c] && (earlier_branches_full || branch_mispred_conflict))
          && !(window_ras_op[c] && earlier_ras_op);
    end
    // Grants can arrive late from the store queue. Register the owner's
    // resource requirements and the grant-independent retirement decision.
    always_ff @(posedge clock) begin
      prefix_ready_q[c] <= !reset && !flush_pipe && (&window_eligible[c:0]);
      prefix_store_q[c] <= |window_store[c:0];
      prefix_drain_q[c] <= |window_drain[c:0];
    end
    always_ff @(posedge clock) begin
      head_wb_q[c] <= window_wb[c];
      head_trap_q[c] <= next_head[c].trap;
      head_wen_q[c] <= window_store[c];
      head_control_flow_q[c] <= window_branch[c];
      head_ras_op_q[c] <= window_ras_op[c];
      head_mispredict_q[c] <= window_mispredict[c];
      head_bpu_mispredict_q[c] <= window_bpu_mispredict[c];
      head_drains_sq_q[c] <= window_drain[c];
      head_special_non_trap_q[c] <= special_non_trap_next;
      if (reset || flush_pipe) begin
        head_wb_q[c] <= 1'b0;
        head_trap_q[c] <= 1'b0;
        head_wen_q[c] <= 1'b0;
        head_control_flow_q[c] <= 1'b0;
        head_ras_op_q[c] <= 1'b0;
        head_mispredict_q[c] <= 1'b0;
        head_bpu_mispredict_q[c] <= 1'b0;
        head_drains_sq_q[c] <= 1'b0;
        head_special_non_trap_q[c] <= 1'b0;
      end
    end
`ifdef RAPT_SVA_ACTIVE
    `RAPT_SVA(clock, reset, ROB_WINDOW_BYPASS_EQUIVALENT,
              next_head[c] === reference_next[next_index])
    wire [RBits-1:0] owner = commit_index[c];
`ifdef SYNTHESIS
    wire special_non_trap = rob_atomic[owner];
`else
    wire special_non_trap = rob_atomic[owner] || rob_entry[owner].difftest_skip;
`endif
    wire flags_match = head_trap_q[c] == rob_entry[owner].trap
        && head_wen_q[c] == rob_entry[owner].wen
        && head_control_flow_q[c] == rob_control_flow[owner]
        && head_ras_op_q[c] == rob_ras_op[owner]
        && head_mispredict_q[c] == rob_entry[owner].mispredict
        && head_bpu_mispredict_q[c] == rob_bpu_mispredict[owner]
        && head_drains_sq_q[c] == rob_drains_sq[owner]
        && head_special_non_trap_q[c] == special_non_trap
        && (c != 0 || head_atomic_q == rob_atomic[owner]);
    `RAPT_SVA_IMPLY(clock, reset, ROB_HEAD_FLAGS_EQUIVALENT, rob_entry_busy[owner], flags_match)
    wire head_wb_matches = head_wb_q[c] == (rob_entry[commit_index[c]].state == rapt_pkg::ROB_WB);
`endif
    `RAPT_SVA(clock, reset, ROB_HEAD_WB_EQUIVALENT, head_wb_matches)
  end
  // Precompute the redirect for the four possible external grant combinations
  // while advancing the retirement window. The grant mux alone remains on
  // the outbound path to every speculative owner in the core.
  for (genvar g = 0; g < 4; g++) begin : g_flush_grants
    logic [CommitWidth-1:0] redirect;
    for (genvar c = 0; c < CommitWidth; c++) begin : g_prefix
      assign redirect[c] = window_flush[c] && (&window_eligible[c:0])
          && (g[0] || !(|window_store[c:0])) && (g[1] || !(|window_drain[c:0]));
    end
    always_ff @(posedge clock) flush_on_grant_q[g] <= !reset && !flush_pipe && (|redirect);
  end
  always_ff @(posedge clock) begin
    head_atomic_q <= next_head[0].atomic;
    head_drain_q        <= next_head[0].state == rapt_pkg::ROB_WB
        && next_head[0].drains_sq;
    head_fence_time_q   <= next_head[0].fence_time;
    head_cbo_q          <= next_head[0].cbo;
    head_cbo_inval_q    <= next_head[0].cbo_inval;
    head_fence_i_kind_q <= next_head[0].fence_i_kind;
    if (reset || flush_pipe) begin
      head_atomic_q <= 1'b0;
      head_drain_q        <= 1'b0;
      head_fence_time_q   <= 1'b0;
      head_cbo_q          <= 1'b0;
      head_cbo_inval_q    <= 1'b0;
      head_fence_i_kind_q <= 1'b0;
    end
  end
  assign writeback_drain = !reset && (head_drain_q || debug_drain_req);
  // FENCE.I and debug halt publish dirty data. In particular, SBA stack reads
  // used by GDB's unwinder must see committed spills before halted is reported.
  // Translation fences and ordinary FENCE preserve dirty cache contents.
  // The decoded kind distinguishes FENCE.I from SFENCE, which also carries fence_i.
  assign writeback_clean = !reset && (debug_drain_req
      || (head_drain_q && !head_trap_q[0] && head_fence_i_kind_q));
  // The IOQ completion has already translated and checked this block. ZERO
  // owns an SQ entry and therefore never requests this precommit operation.
  assign writeback_cbo = !reset && head_drain_q && !head_trap_q[0] && head_cbo;
  assign writeback_cbo_invalidate = writeback_cbo && head_cbo_inval;
  assign writeback_block = cbo_block_q;
`ifdef RAPT_SVA_ACTIVE
  wire head_drain_matches = head_drain_q == (rob_entry_busy[rob_head]
      && rob_entry[rob_head].state == rapt_pkg::ROB_WB && rob_drains_sq[rob_head]);
`endif
  `RAPT_SVA(clock, reset, ROB_HEAD_DRAIN_EQUIVALENT, head_drain_matches)
  // A registered completion already includes the SQ ordering point. Admission
  // serializes its owner, so no younger store can appear before retirement.
  // Special operations retire alone. The registered prefix limits SQ marks and BPU updates.
  logic [CommitWidth-1:0] retiring_mispredict;
  wire drain_ready = writeback_done && (RegisteredDrainCompletion || rou_lsu.sq_empty);
  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_index
    assign commit_index[c] = RBits'((int'(rob_head) + c) % ROB_SIZE);
    // Resolve external grants for the complete prefix in parallel.
    wire store_ready = !prefix_store_q[c] || rou_lsu.sq_ready;
    wire ordered_ready = !prefix_drain_q[c] || drain_ready;
    assign commit_fire[c] = !reset && !recieved_trap && prefix_ready_q[c]
        && (c == 0 || !serialize_in_flight) && store_ready && ordered_ready;
`ifdef RAPT_SVA_ACTIVE
    // Compare the grant-independent decision with a scan of the registered owners.
    logic expected_fire;
    always_comb begin
      automatic int stores = 0;
      automatic int branches = 0;
      automatic logic bpu_mispred_seen = 0;
      automatic logic ras_seen = 0;
      expected_fire = !reset && !recieved_trap;
      for (int i = 0; i <= c; i++) begin
        automatic
        logic
        special = head_trap_q[i] || head_special_non_trap_q[i] || (i == 0 && serialize_in_flight);
        automatic logic store_ok = !head_wen_q[i] || (rou_lsu.sq_ready && stores < StoreMarks);
        automatic logic branch_ok = !head_control_flow_q[i]
            || (branches < BranchMarks
                && (branches == 0
                    || (!head_mispredict_q[i] && !head_bpu_mispredict_q[i] && !bpu_mispred_seen)));
        automatic logic ras_ok = !head_ras_op_q[i] || !ras_seen;
        expected_fire &= head_wb_q[i] && store_ok
            && (!head_drains_sq_q[i] || drain_ready) && branch_ok && ras_ok
            && (!special || (i == 0 && c == 0)) && (i == c || !head_mispredict_q[i]);
        stores += int'(head_wen_q[i]);
        branches += int'(head_control_flow_q[i]);
        bpu_mispred_seen |= head_control_flow_q[i] && head_bpu_mispredict_q[i];
        ras_seen |= head_ras_op_q[i];
      end
    end
    `RAPT_SVA(clock, reset, ROB_COMMIT_PREFIX_EQUIVALENT, commit_fire[c] == expected_fire)
`endif
    assign retiring_mispredict[c] = commit_fire[c] && head_control_flow_q[c]
        && head_mispredict_q[c];
  end
  always_comb begin
    commit_count = 0;
    youngest_commit = h0;
    store_commit = h0;
    second_store_commit = h0;
    second_store_valid = 1'b0;
    branch_commit = h0;
    branch_commit_slot = '0;
    prior_branch_commit_slot = '0;
    prior_branch_commit_valid = 1'b0;
    store_commit_slot = '0;
    store_commit_valid = 1'b0;
    branch_commit_valid = 1'b0;
    for (int c = 0; c < CommitWidth; c++) begin
      if (commit_fire[c]) begin
        commit_count = c + 1;
        youngest_commit = commit_index[c];
        if (head_wen_q[c]) begin
          if (StoreMarks == 2 && store_commit_valid) begin
            second_store_commit = commit_index[c];
            second_store_valid = 1'b1;
          end else begin
            store_commit = commit_index[c];
            store_commit_slot = CommitSlotBits'(c);
            store_commit_valid = 1'b1;
          end
        end
        if (head_control_flow_q[c]) begin
          if (BranchMarks == 2 && branch_commit_valid) begin
            prior_branch_commit_slot = branch_commit_slot;
            prior_branch_commit_valid = 1'b1;
          end
          branch_commit = commit_index[c];
          branch_commit_slot = CommitSlotBits'(c);
          branch_commit_valid = 1'b1;
        end
      end
    end
  end
  assign commit_branch_mispredict = |retiring_mispredict;
  assign head0_valid = recieved_trap || commit_fire[0];
  wire grant_redirect = flush_on_grant_q[{drain_ready, rou_lsu.sq_ready}];
  assign head0_flush = recieved_trap || (!reset && grant_redirect);
`ifdef RAPT_SVA_ACTIVE
  wire commit_redirect = commit_branch_mispredict || (commit_fire[0]
      && ((serialize_in_flight && serial_restart) || head_trap_q[0] || head_atomic_q));
  `RAPT_SVA(clock, reset, ROB_FLUSH_GRANT_EQUIVALENT,
            head0_flush == (recieved_trap || commit_redirect))
`endif
  assign flush_pipe = head0_flush || debug_halt_flush || debug_resume_flush;
  // Mispredicts, atomics, and CSR ops that do not change fetch translation may
  // consume the prefetch started on this flush. Privilege, page-table, PMP,
  // fence.i, and sfence updates are visible only after this edge.
  wire fetch_context_changes = debug_halt_flush || debug_resume_flush || recieved_trap
      || debug.step || debug_break_entry
      || (commit_fire[0] && fetch_uop_changes(
      h0
  ));
  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_npc
    wire [RBits-1:0] successor = RBits'((int'(commit_index[c]) + 1) % ROB_SIZE);
    wire [RBits-1:0] owner = commit_index[c];
    always_comb begin
      if (recovery_pending && recovery_owner_current && owner == recovery_owner)
        commit_npc[c] = recovery_target;
      else if (commit_uop[c].execute.sys.mret || commit_uop[c].execute.sys.sret)
        commit_npc[c] = xret_npc_q;
      else if (successor != rob_tail && rob_entry_busy[successor])
        commit_npc[c] = {commit_uop[c+1].pc, 1'b0};
      else commit_npc[c] = youngest_npc;
    end
  end
  assign rou_cmu.next_pc = debug_resume_flush ? debug.resume_pc
      : debug_break_entry ? {commit_uop[0].pc, 1'b0} : debug_halt_flush ? commit_npc_q :
      recieved_trap || rob_entry[youngest_commit].trap
      || youngest_uop.execute.sys.ecall || youngest_uop.execute.sys.ebreak
      ? trap_vector : commit_npc[commit_count != 0 ? commit_count-1 : 0];
  for (genvar entry = 0; entry < ROB_SIZE; entry++) begin : g_generation
    always_ff @(posedge clock) begin
      if (reset) rob_next_generation[entry] <= '0;
      else begin
        // Survives flush: reusing a physical slot creates a new identity.
        for (int s = 0; s < NumSlots; s++)
        if (deq_fire[s] && int'(rob_alloc[s]) == entry)
          rob_next_generation[entry] <= rob_next_generation[entry] + 1'b1;
      end
    end
  end

  // Redirect payload is published only by flush_apply on the following cycle.
  always_ff @(posedge clock) begin
    if (flush_pipe) flush_target_r <= rou_cmu.next_pc;
  end
  always_ff @(posedge clock) begin
    if (reset) begin
      flush_apply <= 1'b0;
      fetch_context_stable <= 1'b0;
      commit_npc_q <= PcW'(`RAPT_PC_INIT);
    end else begin
      flush_apply <= flush_pipe;
      fetch_context_stable <= flush_pipe && !fetch_context_changes;
      if (head0_valid || debug_resume_flush) commit_npc_q <= rou_cmu.next_pc;
    end
  end
  always_ff @(posedge clock) begin
    for (int s = 0; s < NumSlots; s++) begin
      if (deq_fire[s]) begin
        // The checkpoint target was captured when this registered group was accepted.
        if (allocation[s].uop.execute.branch.jump && !allocation[s].uop.execute.branch.indirect)
          youngest_npc <= allocation[s].uop.pc + PcW'($signed(allocation[s].uop.imm));
        else if (uoq_checkpoint_valid[deq_index[s]] && control_flow(allocation[s].uop)) begin
          if (DirectRenameInput && RenameWidth == NumSlots)
            youngest_npc <= {rnu_rou.slot[s].pnpc[PcW-1:1], 1'b0};
          else youngest_npc <= {prediction[NumCompletions+s][PcW-1:1], 1'b0};
        end else begin
          youngest_npc <= allocation[s].uop.pc + (allocation[s].uop.c ? PcW'(2) : PcW'(4));
        end
      end
    end
    if (recovery_pending && recovery_owner_current) youngest_npc <= recovery_target;
    for (int p = 0; p < NumCompletions; p++) begin
      if (completion_valid[p] && completion[p].dest == h0
          && (commit_uop[0].execute.sys.mret || commit_uop[0].execute.sys.sret))
        xret_npc_q <= completion[p].npc;
    end
  end
  always_ff @(posedge clock) begin
    if (reset || flush_pipe) begin
      rob_head <= '0;
      rob_tail <= '0;
      recieved_trap <= 1'b0;
      recieved_sw_trap <= 1'b0;
      trap_cause <= '0;
      rob_full_r <= 1'b0;
      pmu_rob_full <= 1'b0;
    end else begin
      if (fast_rewind_fire) rob_tail <= RBits'((int'(recovery_owner) + 1) % ROB_SIZE);
      else rob_tail <= RBits'((int'(rob_tail) + dispatch_count) % ROB_SIZE);
      rob_head <= rob_head_next;
      pmu_rob_full <= (&rob_entry_busy) && !rob_full_r;
      rob_full_r <= &rob_entry_busy;
      if (commit_count != 0 || rob_empty) begin
        recieved_trap <= async_trap_pending && !(debug.step && commit_count != 0);
        recieved_sw_trap <= clint_sw_trap;
        if (async_trap_pending) trap_cause <= async_trap_cause;
        trap_pc <= commit_count != 0 ? rou_cmu.next_pc : commit_npc_q;
      end
    end
  end
  // Resolve same-owner port priority once per completion field. For each
  // owner and field, at most one port then contributes a nonzero payload.
  typedef struct packed {
    rapt_pkg::completion_updates_t updates;
    logic mispredict, btaken, wen, trap, csr_wen, fp_flags_valid, skip;
    logic [4:0] fp_flags;
  } writeback_flags_t;
  rapt_pkg::completion_updates_t effects[NumCompletions];
  writeback_flags_t port_flags[NumCompletions];
  for (genvar p = 0; p < NumCompletions; p++) begin : g_writeback_flags
    always_comb begin
      effects[p] = completion_valid[p] ? completion[p].updates : '0;
      effects[p].control_flow &= ControlFlowPorts[p];
    end
    always_comb begin
      automatic rapt_pkg::completion_updates_t winner;
      automatic logic last;
      winner = effects[p];
      last = completion_valid[p];
      for (int q = p + 1; q < NumCompletions; q++) begin
        if (completion[q].dest == completion[p].dest) begin
          winner &= ~effects[q];
          last &= !completion_valid[q];
        end
      end
      port_flags[p].updates = winner;
      port_flags[p].mispredict = winner.control_flow && completion_mispredict[p];
      port_flags[p].btaken = winner.control_flow && completion[p].btaken;
      port_flags[p].wen = winner.memory && completion[p].wen && !completion[p].trap;
      port_flags[p].trap = winner.exception && completion[p].trap;
      port_flags[p].csr_wen = winner.system_state && completion[p].csr_wen;
      port_flags[p].fp_flags_valid = winner.system_state && completion[p].fp_flags_valid;
      port_flags[p].fp_flags = winner.system_state ? completion[p].fp_flags : '0;
      port_flags[p].skip = last && completion[p].difftest_skip;
    end
  end
`ifdef RAPT_ROB_NPC_SHADOW
  logic [PcW-1:1] allocation_seq_npc[NumSlots];
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_seq_npc
    wire [PcW-1:0] next_pc = allocation[s].uop.pc + (allocation[s].uop.c ? PcW'(2) : PcW'(4));
    assign allocation_seq_npc[s] = next_pc[PcW-1:1];
  end
`endif
  // Each physical owner has one local state writer. Priority at an edge is
  // reset/flush > retire > completion > endpoint acceptance > allocation >
  // pending operand snoop. Only the small port dimensions are procedural.
  for (genvar entry = 0; entry < ROB_SIZE; entry++) begin : g_rob_state
    localparam int CompleteBits = rapt_pkg::index_bits(NumCompletions);
    logic allocate_hit, complete_hit;
    logic [SlotBits-1:0] allocate_lane;
    logic [CompleteBits-1:0] complete_lane;
    if (NumSlots == 1) begin : g_single_lane
      assign allocate_lane = '0;
    end else if (ROB_SIZE % (2 ** SlotBits) == 0) begin : g_banked_lane
      // On a write, entry = (tail + lane) mod ROB_SIZE. The low bits therefore
      // select one shared lane mux for every entry with the same bank number.
      assign allocate_lane = SlotBits'(entry) - SlotBits'(rob_tail);
    end else begin : g_wrapped_lane
      always_comb begin
        allocate_lane = '0;
        for (int s = 0; s < NumSlots; s++)
        if (int'(rob_alloc[s]) == entry) allocate_lane = SlotBits'(s);
      end
    end
    always_comb begin
      allocate_hit = 1'b0;
      for (int s = 0; s < NumSlots; s++) begin
        if (deq_fire[s] && int'(rob_alloc[s]) == entry) begin
          allocate_hit = 1'b1;
        end
      end
      complete_hit  = 1'b0;
      complete_lane = '0;
      for (int p = 0; p < NumCompletions; p++) begin
        if (completion_valid[p] && int'(completion[p].dest) == entry) begin
          complete_hit  = 1'b1;
          complete_lane = CompleteBits'(p);
        end
      end
    end
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_ALLOCATION_LANE_IDENTITY, allocate_hit,
                    deq_fire[allocate_lane] && int'(rob_alloc[allocate_lane]) == entry)
    assign registered_flags[entry].state = rob_entry[entry].state;
    assign registered_flags[entry].trap = rob_entry[entry].trap;
    assign registered_flags[entry].wen = rob_entry[entry].wen;
    assign registered_flags[entry].control_flow = rob_control_flow[entry];
    assign registered_flags[entry].ras_op = rob_ras_op[entry];
    assign registered_flags[entry].serializing = rob_serializing[entry];
    assign registered_flags[entry].mispredict = rob_entry[entry].mispredict;
    assign registered_flags[entry].bpu_mispredict = rob_bpu_mispredict[entry];
    assign registered_flags[entry].atomic = rob_atomic[entry];
    assign registered_flags[entry].drains_sq = rob_drains_sq[entry];
    assign registered_flags[entry].fence_time = rob_fence_time[entry];
    assign registered_flags[entry].cbo = rob_cbo[entry];
    assign registered_flags[entry].cbo_inval = rob_cbo_inval[entry];
    assign registered_flags[entry].fence_i_kind = rob_fence_i_kind[entry];
`ifndef SYNTHESIS
    assign registered_flags[entry].difftest_skip = rob_entry[entry].difftest_skip;
`endif
    writeback_flags_t wb;
    always_comb begin
      wb = '0;
      for (int p = 0; p < NumCompletions; p++)
      if (int'(completion[p].dest) == entry) wb |= port_flags[p];
    end
    retire_flags_t next_flags;
    always_comb begin
      next_flags = allocate_hit ? allocation_flags[allocate_lane] : registered_flags[entry];
      if (!DirectDispatch) begin
        for (int s = 0; s < ActiveSteerCandidates; s++)
        if (active_endpoint_fire[s] && int'(active_dispatch_index[s]) == entry)
          next_flags.state = rapt_pkg::ROB_EX;
      end
      if (wb.updates.control_flow) begin
        next_flags.mispredict = wb.mispredict;
        next_flags.bpu_mispredict = wb.mispredict;
      end
      if (wb.updates.memory) next_flags.wen = wb.wen;
      if (wb.updates.exception) next_flags.trap = wb.trap;
      if (complete_hit) next_flags.state = rapt_pkg::ROB_WB;
      for (int c = 0; c < CommitWidth; c++)
      if (commit_fire[c] && int'(commit_index[c]) == entry) begin
        next_flags.state = rapt_pkg::ROB_CM;
        next_flags.trap = 1'b0;
        next_flags.wen = 1'b0;
        next_flags.bpu_mispredict = 1'b0;
      end
      if (fast_rewind_fire && entry == int'(recovery_owner)) next_flags.mispredict = 1'b0;
      if (fast_rewind_fire && rob_younger[entry]) begin
        next_flags.state = rapt_pkg::ROB_CM;
        next_flags.trap = 1'b0;
        next_flags.wen = 1'b0;
        next_flags.mispredict = 1'b0;
        next_flags.bpu_mispredict = 1'b0;
      end
      if (reset || flush_pipe) begin
        next_flags.state = rapt_pkg::ROB_CM;
        next_flags.bpu_mispredict = 1'b0;
      end
`ifndef SYNTHESIS
      if (complete_hit) next_flags.difftest_skip = wb.skip;
`endif
    end
`ifdef RAPT_SVA_ACTIVE
    assign reference_next[entry] = next_flags;
`endif
    always_ff @(posedge clock) begin
      rob_entry[entry].trap <= next_flags.trap;
      rob_entry[entry].wen <= next_flags.wen;
      rob_control_flow[entry] <= next_flags.control_flow;
      rob_ras_op[entry] <= next_flags.ras_op;
      rob_serializing[entry] <= next_flags.serializing;
      rob_entry[entry].mispredict <= next_flags.mispredict;
      rob_atomic[entry] <= next_flags.atomic;
      rob_entry[entry].state <= next_flags.state;
      if (allocate_hit) begin
        // ---- ROB entry: control + WB-mutable defaults ----
`ifndef SYNTHESIS
        rob_entry[entry].difftest_skip <= 1'b0;
`endif
        rob_entry[entry].prd <= allocation[allocate_lane].prd;
        rob_entry[entry].prs <= allocation[allocate_lane].prs;
        rob_entry[entry].generation <= allocation[allocate_lane].generation;
        rob_conditional[entry] <= allocation[allocate_lane].uop.execute.branch.conditional;
        rob_drains_sq[entry] <= allocation_flags[allocate_lane].drains_sq;
        rob_fence_time[entry] <= allocation_flags[allocate_lane].fence_time;
        rob_cbo[entry] <= allocation_flags[allocate_lane].cbo;
        rob_cbo_inval[entry] <= allocation_flags[allocate_lane].cbo_inval;
        rob_fence_i_kind[entry] <= allocation_flags[allocate_lane].fence_i_kind;
`ifdef RAPT_V_EXTENSION
        rob_vector_mem[entry] <= is_vector_memory(allocation[allocate_lane].uop);
`endif
        rob_entry[entry].rd <= allocation[allocate_lane].uop.rd;
        rob_entry[entry].btaken <= 1'b0;
        rob_bpu_mispredict[entry] <= 1'b0;
`ifdef RAPT_ROB_NPC_SHADOW
        if (allocation_zero_elim[allocate_lane])
          rob_entry[entry].npc <= allocation_seq_npc[allocate_lane];
`endif
        rob_checkpoint_valid[entry] <= uoq_checkpoint_valid[deq_index[allocate_lane]];
        rob_checkpoint[entry] <= uoq_checkpoint[deq_index[allocate_lane]];
        rob_entry[entry].fp_flags_valid <= 1'b0;
        rob_entry[entry].fp_flags <= '0;
`ifndef SYNTHESIS
        store_addr_witness[entry] <= `RAPT_UOP_TVAL(XLEN, allocation[allocate_lane].uop);
`endif

        // Immutable metadata belongs to the ROB, not execution-unit ports.
        retire_schedule[entry].domain <= allocation[allocate_lane].uop.schedule.domain;
        if (RetireShadow) retire_data[entry] <= allocation_retire_data[allocate_lane];
`ifdef RAPT_SVA_ACTIVE
        retire_imm_shadow[entry] <= allocation[allocate_lane].uop.imm[11:0];
`endif

        rob_dp_spill[entry] <= spill_allocate_index[allocate_lane];
      end
      // The shadow NPC and skip are unconditional completion fields. Resolve their
      // port once; conditional update groups below retain per-field priority.
      if (complete_hit) begin
`ifdef RAPT_ROB_NPC_SHADOW
        rob_entry[entry].npc <= completion[complete_lane].npc[PcW-1:1];
`endif
        rob_entry[entry].difftest_skip <= wb.skip;
      end
      if (wb.updates.control_flow) begin
        rob_entry[entry].btaken <= wb.btaken;
        rob_bpu_mispredict[entry] <= wb.mispredict;
      end
      if (wb.updates.system_state) begin
        rob_entry[entry].csr_wen <= wb.csr_wen;
        rob_entry[entry].fp_flags_valid <= wb.fp_flags_valid;
        rob_entry[entry].fp_flags <= wb.fp_flags;
      end
      for (int p = 0; p < NumCompletions; p++) begin
        if (completion_valid[p] && int'(completion[p].dest) == entry) begin
`ifdef RAPT_RVFI
          if (completion[p].updates.memory) begin
            // Non-trapping tval carries the original effective address; the
            // SQ address is physical and may have canonicalized a Bare alias.
            rvfi_mem_addr[entry]   <= completion[p].tval;
            rvfi_mem_data[entry]   <= completion[p].sq_wdata;
            // x0 has no PRF write. Keep the actual load/AMO result independently
            // so tracing it cannot collapse to the architectural x0 value.
            rvfi_mem_result[entry] <= completion[p].result;
          end
`endif
          if (completion[p].updates.exception) begin
            // A faulting producer must not update the architectural map.
            // This includes FP-to-GPR operations, not just memory faults.
            if (completion[p].trap) rob_entry[entry].rd <= '0;
`ifndef SYNTHESIS
            store_addr_witness[entry] <= completion[p].tval;
`endif
          end
        end
      end

      for (int c = 0; c < CommitWidth; c++)
      if (commit_fire[c] && int'(commit_index[c]) == entry) begin
        rob_entry[entry].csr_wen <= 1'b0;
        rob_entry[entry].fp_flags_valid <= 1'b0;
        rob_checkpoint_valid[entry] <= 1'b0;
        rob_bpu_mispredict[entry] <= 1'b0;
      end
      if (fast_rewind_fire && (rob_younger[entry] || entry == int'(recovery_owner))) begin
        rob_checkpoint_valid[entry] <= 1'b0;
      end
      if (fast_rewind_fire && rob_younger[entry]) begin
        rob_bpu_mispredict[entry] <= 1'b0;
      end
      if (reset || flush_pipe) begin
        rob_checkpoint_valid[entry] <= 1'b0;
        rob_bpu_mispredict[entry] <= 1'b0;
      end
    end
  end
  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_event
    always_comb begin
      rou_cmu.slot[c] = '0;
      rou_cmu.slot[c].valid = commit_fire[c] && !debug_break_entry;
      rou_cmu.slot[c].rd = rob_entry[commit_index[c]].rd;
      rou_cmu.slot[c].prd = rob_entry[commit_index[c]].prd;
      rou_cmu.slot[c].prs = rob_entry[commit_index[c]].prs;
      rou_cmu.slot[c].pc = {commit_uop[c].pc, 1'b0};
`ifdef RAPT_UOP_HAS_INST
      rou_cmu.slot[c].inst = commit_uop[c].inst;
`else
      rou_cmu.slot[c].inst = '0;
`endif
      rou_cmu.slot[c].ras = commit_uop[c].execute.branch.ras;
      rou_cmu.slot[c].c = commit_uop[c].c;
      rou_cmu.slot[c].trap = rob_entry[commit_index[c]].trap;
      rou_cmu.slot[c].atomic = rob_atomic[commit_index[c]];
`ifdef RAPT_V_EXTENSION
      rou_cmu.slot[c].vset = commit_uop[c].vset;
`endif
      rou_cmu.slot[c].npc = debug_break_entry ? {commit_uop[0].pc, 1'b0}
          : rob_entry[commit_index[c]].trap
          || commit_uop[c].execute.sys.ecall || commit_uop[c].execute.sys.ebreak
          ? trap_vector : commit_npc[c];
      rou_cmu.slot[c].ebreak = commit_uop[c].execute.sys.ebreak;
      rou_cmu.slot[c].difftest_skip = rob_entry[commit_index[c]].difftest_skip;
      rou_cmu.slot[c].ben = commit_uop[c].execute.branch.conditional;
      rou_cmu.slot[c].jen = commit_uop[c].execute.branch.jump;
      rou_cmu.slot[c].jren = commit_uop[c].execute.branch.indirect;
      rou_cmu.slot[c].branch_mispredict = rob_bpu_mispredict[commit_index[c]];
      rou_cmu.slot[c].btaken = rob_entry[commit_index[c]].btaken;
`ifdef RAPT_RVFI
      rou_cmu.slot[c].rvfi_trap = rob_entry[commit_index[c]].trap;
      rou_cmu.slot[c].rvfi_npc = rou_cmu.slot[c].npc;
      rou_cmu.slot[c].rvfi_mem_addr = rvfi_mem_addr[commit_index[c]];
      rou_cmu.slot[c].rvfi_mem_wdata = rvfi_mem_data[commit_index[c]];
      rou_cmu.slot[c].rvfi_mem_result = rvfi_mem_result[commit_index[c]];
      rou_cmu.slot[c].rvfi_mem_wen = rob_entry[commit_index[c]].wen;
      rou_cmu.slot[c].rvfi_inst = commit_uop[c].rvfi_inst;
`endif
    end
  end
`ifdef RAPT_ROB_NPC_SHADOW
  for (genvar c = 0; c < CommitWidth; c++) begin : g_npc_shadow_check
    wire [RBits-1:0] owner = commit_index[c];
    wire [PcW-1:0] shadow_npc = rob_entry[owner].trap
        || commit_uop[c].execute.sys.ecall || commit_uop[c].execute.sys.ebreak
        ? trap_vector : {rob_entry[owner].npc, 1'b0};
    `RAPT_SVA_IMPLY(clock, reset, ROB_NPC_MATCHES_SHADOW, commit_fire[c] && !debug_break_entry,
                    rou_cmu.slot[c].npc == shadow_npc)
  end
`endif
  assign rou_cmu.tage_meta = branch_uop.execute.branch.tage_meta;
  assign rou_cmu.prior_tage_meta = prior_branch_commit_valid
      ? prior_branch_uop.execute.branch.tage_meta : '0;
  assign rou_cmu.branch_target_pc = commit_npc[branch_commit_slot];
  assign rou_cmu.ben = branch_commit_valid && branch_uop.execute.branch.conditional;
  assign rou_cmu.jen = branch_commit_valid && branch_uop.execute.branch.jump;
  assign rou_cmu.jren = branch_commit_valid && branch_uop.execute.branch.indirect;
  assign rou_cmu.btaken = rob_entry[branch_commit].btaken;
  assign rou_cmu.atomic_sc = rob_atomic[h0] && commit_uop[0].execute.int_op.atomic_sc;
  // Interrupts and faulting heads must not publish instruction maintenance.
  // Keep the decoder serialization flags; SFENCE/SINVAL only maintain translation.
  // A debugger may have patched an instruction through SBA while halted.
  assign rou_cmu.fence_i = debug_resume_flush || (commit_fire[0] && !head_trap_q[0]
      && commit_uop[0].execute.sys.fence_i
      && (`RAPT_SFENCE_KEEP_STATE < 2 || !commit_uop[0].execute.sys.fence));
  // Decoder fence flags still serialize CBO dispatch/retirement and replay
  // younger work. They must not turn CBO into a whole-cache/TLB flush.
  assign head_cbo       = head_cbo_q;
  assign head_cbo_inval = head_cbo_inval_q;
  assign rou_cmu.fence_time = commit_fire[0] && !head_trap_q[0] && head_fence_time_q;
`ifdef RAPT_SVA_ACTIVE
  wire uop_head_cbo = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_CBO_CLEAN
      || commit_uop[0].execute.sys.kind == rapt_pkg::SYS_CBO_INVAL
      || commit_uop[0].execute.sys.kind == rapt_pkg::SYS_CBO_ZERO;
  wire head_sys_meta_matches = !rob_entry_busy[h0] || (
      head_cbo_q == uop_head_cbo
      && head_cbo_inval_q == (commit_uop[0].execute.sys.kind == rapt_pkg::SYS_CBO_INVAL)
      && head_fence_i_kind_q == (commit_uop[0].execute.sys.kind == rapt_pkg::SYS_FENCE_I)
      && head_fence_time_q == (commit_uop[0].execute.sys.fence && !uop_head_cbo));
`endif
  `RAPT_SVA(clock, reset, ROB_HEAD_SYS_META_EQUIVALENT, head_sys_meta_matches)
  // A serializing fence owns the head while its resolved completion arrives.
  // Use the accepted completion, not dispatch operands that may still have tags.
  if (`RAPT_SFENCE_SELECTIVE != 0) begin : g_sfence_descriptor
    localparam int VpnBits = XLEN == 64 ? 27 : 20;
    logic valid_q;
    logic [VpnBits+9:0] payload_q;
    logic [RBits-1:0] owner_q;
    logic [GenerationBits-1:0] generation_q;
    logic head_sfence, owner_matches;
    assign head_sfence   = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_TRANSLATION;
    assign owner_matches = valid_q && owner_q == h0 && generation_q == rob_entry[h0].generation;
    always_ff @(posedge clock) begin
      if (reset || flush_pipe || (commit_fire[0] && head_sfence)) begin
        valid_q <= 1'b0;
      end else begin
        for (int p = 0; p < NumCompletions; p++) begin
          if (completion_valid[p] && completion[p].dest == h0 && head_sfence
              && !completion[p].trap) begin
            valid_q <= 1'b1;
            payload_q <= completion[p].result[VpnBits+9:0];
            owner_q <= completion[p].dest;
            generation_q <= completion[p].generation;
          end
        end
      end
    end
    assign rou_cmu.sfence_all_vpn = serial_imm[0];
    assign rou_cmu.sfence_all_asid = serial_imm[1];
    assign rou_cmu.sfence_vpn = 27'(payload_q[VpnBits-1:0]);
    assign rou_cmu.sfence_asid = payload_q[VpnBits+:9];
    assign rou_cmu.sfence_valid = rou_cmu.fence_time && head_sfence && owner_matches
        && (rou_cmu.sfence_all_vpn || !payload_q[VpnBits+9]);
    `RAPT_SVA_IMPLY(clock, reset, SFENCE_DESCRIPTOR_OWNED, rou_cmu.fence_time && head_sfence,
                    owner_matches)
  end else begin : g_full_sfence
    assign rou_cmu.sfence_valid = 1'b0;
    assign rou_cmu.sfence_all_vpn = 1'b0;
    assign rou_cmu.sfence_all_asid = 1'b0;
    assign rou_cmu.sfence_vpn = '0;
    assign rou_cmu.sfence_asid = '0;
  end
`ifdef RAPT_SVA_ACTIVE
  wire maintenance_retires = commit_fire[0] && !recieved_trap && !head_trap_q[0];
  wire maintenance_requested = (rou_cmu.fence_i || rou_cmu.fence_time) && !debug_resume_flush;
`endif
  `RAPT_SVA_IMPLY(clock, reset, ROB_MAINTENANCE_NEEDS_RETIRE, maintenance_requested,
                  maintenance_retires)
  // CBOM drains the SQ and cleans its physical block before retirement.
  // ZERO instead uses its committed SQ store descriptor.
  // A successful serializing CBO completion supplies its block offset.
  // With an inclusive write-back L2, cbo.clean must also push dirty lines
  // out of L2 to main memory for non-coherent DMA masters.
  wire head_cbo_clean = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_CBO_CLEAN;
  assign rou_cmu.cbo_inval = commit_fire[0] && !recieved_trap
      && !head_trap_q[0]
      && (head_cbo_inval || (rapt_pkg::L2LinkConfig.cache && head_cbo_clean));
  assign rou_cmu.cbo_block = cbo_block_q;
  assign rou_cmu.flush_pipe = flush_pipe;
  assign rou_cmu.flush_redirect = flush_apply;
  assign rou_cmu.fetch_context_stable = fetch_context_stable;
  assign rou_cmu.redirect_pc = flush_target_r;
  assign rou_cmu.time_trap = recieved_trap;
  wire counter_write = serial_imm inside {
    `RAPT_CSR_MCYCLE_, `RAPT_CSR_MCYCLEH, `RAPT_CSR_MINSTRET, `RAPT_CSR_MINSTRETH,
    [`RAPT_CSR_MHPMCOUNTER3:`RAPT_CSR_MHPMCOUNTER31],
    [`RAPT_CSR_MHPMCOUNTER3H:`RAPT_CSR_MHPMCOUNTER31H]
  };
  assign rou_cmu.data_context_change = debug_halt_flush || debug_resume_flush
      || (commit_fire[0] && (head_trap_q[0] || commit_uop[0].execute.sys.ecall
          || commit_uop[0].execute.sys.ebreak || commit_uop[0].execute.sys.mret
          || commit_uop[0].execute.sys.sret
          || (rou_csr.csr_wen && !rapt_pkg::local_trap_csr(serial_imm) && !counter_write)));
  assign rou_cmu.rob_head = rob_head;
  // Floating-point flags accumulate only across the actual in-order retire
  // prefix. Several FP instructions (including WAWs) may retire together;
  // younger speculative results and faulting instructions have no CSR effect.
  logic fp_commit_flags_valid, fp_commit_dirty;
  logic [4:0] fp_commit_flags;
  always_comb begin
    fp_commit_flags_valid = 1'b0;
    fp_commit_flags = '0;
    fp_commit_dirty = 1'b0;
    for (int c = 0; c < CommitWidth; c++) begin
      if (fp_commit_valid[c]) begin
        fp_commit_flags_valid |= rob_entry[commit_index[c]].fp_flags_valid;
        if (rob_entry[commit_index[c]].fp_flags_valid)
          fp_commit_flags |= rob_entry[commit_index[c]].fp_flags;
        fp_commit_dirty |= fp_retire_valid[c]
            || (rob_entry[commit_index[c]].fp_flags_valid
                && |rob_entry[commit_index[c]].fp_flags);
      end
    end
  end

  // The Difftest harness samples this before the retirement edge.
  logic commit_trap  /* verilator public_flat_rd */;
  assign commit_trap = head_trap_q[0];
  `RAPT_SVA_IMPLY(clock, reset, ROB_TRAP_HAS_OLDEST_CAUSE, commit_fire[0] && commit_trap,
                  oldest_exception_valid && oldest_exception_owner == h0)
  assign rou_csr.pc = recieved_trap ? trap_pc : {commit_uop[0].pc, 1'b0};
  assign rou_csr.debug_access = debug.csr_sel;
  assign rou_csr.debug_enable = debug.enable;
  assign rou_csr.debug_resume = debug_resume_flush;
  assign rou_csr.resume_prv = debug.resume_prv;
  assign rou_csr.stopcount = debug.stopcount;
  wire commit_csr_write = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.valid
      && rob_entry[h0].csr_wen;
  assign rou_csr.csr_wen = debug.csr_sel ? debug.csr_we : commit_csr_write;
  assign rou_csr.csr_wdata = debug.csr_sel ? XLEN'(debug.reg_wdata) : csr_wdata_q;
  assign rou_csr.csr_addr = debug.csr_sel ? debug.reg_addr : serial_imm;
  assign rou_csr.fp_flags_valid = fp_commit_flags_valid;
  assign rou_csr.fp_flags = fp_commit_flags;
  assign rou_csr.fp_dirty = fp_commit_dirty;
  assign rou_csr.ecall = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.ecall;
  assign rou_csr.ebreak = !recieved_trap && !commit_trap && !debug_break_entry
      && commit_uop[0].execute.sys.ebreak;
  assign rou_csr.mret = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.mret;
  assign rou_csr.sret = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.sret;
  assign rou_csr.trap = recieved_trap || commit_trap;
  assign rou_csr.tval = recieved_trap ? '0
      : commit_trap && oldest_exception_valid ? oldest_exception_tval : '0;
`ifdef RAPT_H_EXTENSION
  wire oldest_is_guest_pf = !recieved_trap && commit_trap && oldest_exception_valid
      && (oldest_exception_cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT)
          || oldest_exception_cause == 6'(`RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT)
          || oldest_exception_cause == 6'(`RAPT_CAUSE_STORE_GUEST_PAGE_FAULT));
  assign rou_csr.tval2 = oldest_is_guest_pf ? {2'b00, oldest_exception_gpaddr} : '0;
  // Implicit VS-stage PTE read (64-bit load pseudoinstruction 0x3000).
  assign rou_csr.htinst = (oldest_is_guest_pf && oldest_exception_gptw
      && (|oldest_exception_gpaddr)) ? XLEN'(32'h3000) : '0;
  assign rou_csr.explicit_guest_trap = !recieved_trap && commit_trap && oldest_exception_valid
      && oldest_exception_explicit_guest;
`else
  assign rou_csr.tval2 = '0;
  assign rou_csr.htinst = '0;
  assign rou_csr.explicit_guest_trap = 1'b0;
`endif
  assign rou_csr.cause = recieved_trap ? trap_cause
      : oldest_exception_valid ? {oldest_exception_cause[5], {(XLEN-6){1'b0}}, oldest_exception_cause[4:0]} : '0;
  assign rou_csr.valid = recieved_trap || (commit_fire[0] && !debug_break_entry
      && (commit_uop[0].execute.sys.valid || commit_trap))
      || fp_commit_flags_valid || fp_commit_dirty;
  // Faulting instructions still leave the ROB and deliver their exception,
  // but do not retire architecturally. commit_special confines these events
  // to a single head entry; interrupts already suppress commit_count.
  assign rou_csr.retire_count = (commit_fire[0] && (commit_trap
      || commit_uop[0].execute.sys.ecall || commit_uop[0].execute.sys.ebreak))
      ? '0 : RetireBits'(commit_count);
  wire head_fence = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_FENCE && !serial_imm[0];
  assign rou_csr.fence_retired = commit_fire[0] && !recieved_trap && !commit_trap
      && !debug_break_entry && head_fence;
  assign rou_lsu.store = store_commit_valid && !rob_entry[store_commit].trap;
  assign rou_lsu.dest = store_commit;
  // A trapping instruction is confined to slot zero and never forms a pair.
  assign rou_lsu.second_store = second_store_valid;
  assign rou_lsu.second_dest = second_store_commit;
`ifndef SYNTHESIS
  assign rou_lsu.sq_vaddr = store_addr_witness[store_commit];
  assign rou_lsu.second_sq_vaddr = store_addr_witness[second_store_commit];
`else
  assign rou_lsu.sq_vaddr = '0;
  assign rou_lsu.second_sq_vaddr = '0;
`endif
  assign rou_lsu.pc = {store_uop.pc, 1'b0};
  assign rou_lsu.valid = store_commit_valid;
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_STEP_ONE_OWNER, debug.step && debug_step_issued_q,
                  !enq_fire[0])
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_STEP_ONE_COMMIT, debug.step, commit_count <= 1)
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_RESUME_DRAINED, debug_resume_flush,
                  rob_empty && flush_pipe && recovery.redirect_valid)
  `RAPT_SVA_NEXT(clock, reset, DEBUG_RESUME_PC, debug_resume_flush,
                 debug.resume_ack && flush_apply && commit_npc_q == $past(debug.resume_pc))
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_EBREAK_NO_TRAP, debug_ebreak,
                  !rou_csr.valid && !rou_cmu.slot[0].valid)
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_HALT_CLEAN_DRAIN, debug_halt_flush,
                  writeback_drain && writeback_clean && writeback_done)
  // Narrow PMU state remains independent of the wide commit record muxes.
  logic pmu_branch_flush, pmu_nonbranch_flush, pmu_sq_stall;
`ifndef SYNTHESIS
  // Observational only. Register event identity before pointers/payload change.
  // Flush suppresses ROB writes, but the retiring head still retires on that
  // edge. The host handles retire first, then cancels all remaining identities.
  logic [4:0] pmu_cf_events[ROB_SIZE];
  logic pmu_cf_head_busy, pmu_cf_head_waiting;
  logic [31:0] pmu_cf_head_domain;
  // Registered head classification aligned with CMU's registered retire
  // packet, which the simulator samples after the edge.
  logic pmu_head_busy  /* verilator public_flat_rd */;
  logic [1:0] pmu_head_state  /* verilator public_flat_rd */;
  logic [31:0] pmu_head_domain  /* verilator public_flat_rd */;
  logic pmu_head_store_wait  /* verilator public_flat_rd */;
  logic pmu_head_drain_wait  /* verilator public_flat_rd */;
  // Combinational per-entry event decoder keeps the sequential PMU block
  // free of blocking assignment statements.
  function automatic logic [4:0] cf_events(input int unsigned e);
    logic [4:0] events;
    events = '0;
    if (!reset) begin
      if (!flush_pipe) begin
        for (int s = 0; s < NumSlots; s++)
        if (deq_fire[s] && int'(rob_alloc[s]) == e && control_flow(uoq_uops[deq_index[s]]))
          events |= 5'(rapt_pkg::CfAllocate);
        for (int p = 0; p < NumCompletions; p++)
        if (completion_valid[p] && int'(completion[p].dest) == e
            && completion[p].updates.control_flow && rob_control_flow[e]) begin
          events |= 5'(rapt_pkg::CfResolve);
          if (completion_mispredict[p] && !completion[p].trap) events |= 5'(rapt_pkg::CfMispredict);
        end
      end
      for (int c = 0; c < CommitWidth; c++)
      if (commit_fire[c] && int'(commit_index[c]) == e && rob_control_flow[e]) begin
        events |= 5'(rapt_pkg::CfRetire);
        if (rob_entry[e].trap) events |= 5'(rapt_pkg::CfTrap);
      end
    end
    return events;
  endfunction
  always_ff @(posedge clock) begin
    pmu_cf_head_busy <= !reset && rob_entry_busy[h0];
    pmu_cf_head_waiting <= !reset && rob_entry_busy[h0] && rob_entry[h0].state != rapt_pkg::ROB_WB;
    pmu_cf_head_domain <= reset ? '0 : 32'(commit_uop[0].schedule.domain);
    pmu_head_busy <= !reset && rob_entry_busy[h0];
    pmu_head_state <= reset ? rapt_pkg::ROB_CM : rob_entry[h0].state;
    pmu_head_domain <= reset ? '0 : 32'(commit_uop[0].schedule.domain);
    pmu_head_store_wait <= !reset && rob_entry_busy[h0]
        && rob_entry[h0].state == rapt_pkg::ROB_WB && rob_entry[h0].wen
        && !rou_lsu.sq_ready;
    pmu_head_drain_wait <= !reset && rob_entry_busy[h0]
        && rob_entry[h0].state == rapt_pkg::ROB_WB
        && rob_drains_sq[h0] && (!rou_lsu.sq_empty || !writeback_done);
    for (int e = 0; e < ROB_SIZE; e++) pmu_cf_events[e] <= cf_events(e);
  end
`endif
  assign pmu_branch_flush = commit_branch_mispredict;
  assign pmu_nonbranch_flush = flush_pipe && !pmu_branch_flush;
  assign pmu_sq_stall = rob_entry_busy[h0] && rob_entry[h0].state == rapt_pkg::ROB_WB
      && rob_entry[h0].wen && !rou_lsu.sq_ready;
`ifdef RAPT_SVA_ACTIVE
  wire store_address_known = (^rou_lsu.sq_vaddr) !== 1'bx;
`endif
  `RAPT_SVA_IMPLY(clock, reset, ROB_STORE_HAS_ADDR, rou_lsu.valid && rou_lsu.store,
                  store_address_known)
  for (genvar c = 0; c < CommitWidth; c++) begin : g_retire_effect_contract
`ifdef RAPT_SVA_ACTIVE
    wire serial_matches = rob_serializing[commit_index[c]] == (c == 0 && serialize_in_flight);
    wire retiring_trap = rob_entry[commit_index[c]].trap;
    wire no_gpr_destination = rob_entry[commit_index[c]].rd == '0;
    wire retiring_special = commit_special(int'(commit_index[c]), rob_serializing[commit_index[c]]);
    wire retiring_memory_fence = rob_drains_sq[commit_index[c]];
`endif
    `RAPT_SVA_IMPLY(clock, reset, ROB_HEAD_SERIAL_EQUIVALENT, head_wb_q[c], serial_matches)
    `RAPT_SVA_IMPLY(clock, reset, ROB_TRAP_HAS_NO_GPR_DEST, commit_fire[c] && retiring_trap,
                    no_gpr_destination)
    `RAPT_SVA_IMPLY(clock, reset, ROB_COMMIT_NEEDS_BUSY, commit_fire[c],
                    rob_entry_busy[commit_index[c]])
    `RAPT_SVA_IMPLY(clock, reset, ROB_SPECIAL_RETIRES_ALONE, commit_fire[c] && retiring_special,
                    commit_count == 1)
    `RAPT_SVA_IMPLY(clock, reset, ROB_MEMORY_FENCE_DRAINS_MEMORY,
                    commit_fire[c] && retiring_memory_fence, rou_lsu.sq_empty && writeback_done)
  end
  if (RegisteredDrainCompletion) begin : g_registered_drain_contract
    `RAPT_SVA_IMPLY(clock, reset, ROB_DRAIN_DONE_INCLUDES_STORES, writeback_drain && writeback_done,
                    rou_lsu.sq_empty)
    `RAPT_SVA_IMPLY(clock, reset, ROB_DRAIN_OWNER_SERIALIZED, writeback_drain,
                    dispatch_count == 0 && (serialize_in_flight || (debug_halt && rob_empty)))
  end
`ifdef RAPT_SVA_ACTIVE
  wire [RBits-1:0] first_alloc = rob_alloc[0];
`endif
  `RAPT_SVA_NEXT(clock, reset || flush_pipe, ROB_SERIAL_ENTERS_AT_HEAD,
                 deq_fire[0] && admission_serial[0], rob_head == $past(first_alloc))
  for (genvar s = 0; s < NumSlots; s++) begin : g_allocate_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_DISPATCH_SYSOP_ONEHOT, deq_fire[s], $onehot0(
                    {
                      uoq_uops[deq_index[s]].execute.sys.ecall,
                      uoq_uops[deq_index[s]].execute.sys.ebreak,
                      uoq_uops[deq_index[s]].execute.sys.mret,
                      uoq_uops[deq_index[s]].execute.sys.sret
                    }
                    ))
`ifdef RAPT_SVA_ACTIVE
    wire needs_checkpoint = allocation[s].uop.execute.branch.conditional
        || allocation[s].uop.execute.branch.indirect;
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_CHECKPOINT_MATCHES_CONTROL_FLOW, deq_fire[s],
                    uoq_checkpoint_valid[deq_index[s]] == needs_checkpoint)
`endif
    for (genvar p = 0; p < NumCompletions; p++) begin : g_no_alias
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_DISPATCH_WB_NO_ALIAS,
                      deq_fire[s] && completion_valid[p], rob_alloc[s] != completion[p].dest)
    end
  end
  for (genvar s = 0; s < RenameWidth; s++) begin : g_prediction_enqueue_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_PREDICTION_ENQUEUE_INDEX,
                    enq_fire[s] && rnu_rou.checkpoint_valid[s],
                    int'(rnu_rou.checkpoint[s]) < CheckpointEntries)
    for (genvar t = s + 1; t < RenameWidth; t++) begin : g_unique
      `RAPT_SVA_IMPLY(
          clock, reset || flush_pipe, ROB_PREDICTION_ENQUEUE_UNIQUE,
          enq_fire[s] && enq_fire[t] && rnu_rou.checkpoint_valid[s] && rnu_rou.checkpoint_valid[t],
          rnu_rou.checkpoint[s] != rnu_rou.checkpoint[t])
    end
  end
  for (genvar s = 0; s < ScanEntries; s++) begin : g_endpoint_dispatch_contract
`ifdef RAPT_SVA_ACTIVE
    wire endpoint_owned = (rob_entry_busy[dispatch_index[s]]
        && rob_entry[dispatch_index[s]].state == rapt_pkg::ROB_DP)
        || (dispatch_from_allocation[s] && deq_fire[dispatch_source_slot[s]]
            && dispatch_index[s] == rob_alloc[dispatch_source_slot[s]]);
`endif
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_ENDPOINT_ACCEPTS_PENDING, endpoint_fire[s],
                    endpoint_owned)
    for (genvar t = s + 1; t < ScanEntries; t++) begin : g_unique
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_ENDPOINT_ACCEPTS_UNIQUE,
                      endpoint_fire[s] && endpoint_fire[t], dispatch_index[s] != dispatch_index[t])
    end
  end
`ifdef RAPT_SVA_ACTIVE
  wire sva_vector_commit = commit_fire[0] && serialize_in_flight && serial_vector_q;
  wire sva_sys_serializing_commit = commit_fire[0] && serialize_in_flight && serial_restart;
  wire sva_keep_fetch_commit = commit_fire[0] && serialize_in_flight && !serial_restart
      && !head_trap_q[0] && !head_atomic_q;
`endif
  `RAPT_SVA_IMPLY(clock, reset, ROB_SYS_SERIALIZING_FLUSH, sva_sys_serializing_commit, flush_pipe)
  `RAPT_SVA_IMPLY(clock, reset, ROB_SERIAL_KEEP_FETCH, sva_keep_fetch_commit, !flush_pipe)
  `RAPT_SVA_NEXT(clock, reset, ROB_SERIAL_RETIRE_RELEASE, sva_keep_fetch_commit,
                 !serialize_in_flight)
  `RAPT_SVA_IMPLY(clock, reset, ROB_REDIRECT_FOLLOWS_FLUSH, rou_cmu.flush_redirect, flush_apply)
  `RAPT_SVA_IMPLY(clock, reset, ROB_VECTOR_FP_COMMIT_BEFORE_ALLOCATE,
                  sva_vector_commit && fp_retire_valid[0], fp_commit_dirty && dispatch_count == 0)
  `RAPT_SVA_NEXT(clock, reset, ROB_VECTOR_COMMIT_BOUNDARY, sva_vector_commit && !flush_pipe,
                 rob_empty && commit_npc_q == $past(youngest_npc))
  `RAPT_SVA_NEXT(clock, reset, ROB_VECTOR_INTERRUPT_PC,
                 sva_vector_commit && !flush_pipe && async_trap_pending,
                 recieved_trap && trap_pc == $past(youngest_npc))
  `RAPT_SVA_NEXT(clock, reset, ROB_COMMIT_NPC_IS_ARCHITECTURAL, commit_count != 0,
                 commit_npc_q == $past(rou_cmu.next_pc))
  `RAPT_SVA_NEXT(clock, reset, ROB_IDLE_INTERRUPT_CAPTURE,
                 rob_empty && async_trap_pending && !head0_valid, recieved_trap && trap_pc == $past
                 (commit_npc_q))
  `RAPT_SVA_NEXT(clock, reset, ROB_ORPHAN_SERIALIZE_LOCK_CLEARS, serialize_in_flight && rob_empty,
                 !serialize_in_flight)
  `RAPT_SVA_NEXT(clock, reset, ROB_EVERY_FLUSH_REDIRECTS, flush_pipe,
                 flush_apply && flush_target_r == $past(rou_cmu.next_pc))
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_RECOVERY_STOPS_YOUNGER_DISPATCH,
                  recovery_pending, dispatch_count == 0)
`ifdef RAPT_SVA_ACTIVE
  wire recovery_owner_early_completing = EarlyBranchRecovery
      && completion_valid[BranchPortIdx]
      && completion[BranchPortIdx].dest == recovery_owner
      && completion_mispredict[BranchPortIdx];
  wire recovery_owner_live = rob_entry_busy[recovery_owner]
      && (rob_entry[recovery_owner].mispredict || recovery_owner_early_completing);
`endif
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_RECOVERY_OWNER_IS_LIVE, recovery_pending,
                  recovery_owner_live)
  for (genvar c = 1; c < CommitWidth; c++) begin : g_commit_contract
    `RAPT_SVA_IMPLY(clock, reset, ROB_COMMIT_PREFIX, commit_fire[c], commit_fire[c-1])
  end
  for (genvar s = 1; s < NumSlots; s++) begin : g_dispatch_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_DISPATCH_PREFIX, deq_fire[s], deq_fire[s-1])
  end
  for (genvar p = 0; p < NumCompletions; p++) begin : g_completion_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_COMPLETION_LIVE, completion_valid[p],
                    rob_entry_busy[completion[p].dest])
    for (genvar q = p + 1; q < NumCompletions; q++) begin : g_unique
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_COMPLETION_UNIQUE,
                      completion_valid[p] && completion_valid[q],
                      completion[p].dest != completion[q].dest
              || completion[p].generation != completion[q].generation)
    end
  end
endmodule


// Fixed-position rename packet register before the asynchronous PRF read.
// Unlike a ring head mux, output PR tags are driven directly by registers.
// Partial consumption compacts the remaining suffix; refill is accepted only
// when the old batch is fully consumed, preserving an ordered prefix.
module rapt_operand_stage #(
    parameter int Width = rapt_pkg::RenameWidth,
    parameter type UopT = rapt_pkg::uop_t,
    parameter int XLEN = `RAPT_XLEN,
    parameter int PLEN = `RAPT_PHY_LEN,
    parameter int CheckpointBits = rapt_pkg::BranchCheckpointBits
) (
    input logic clock,
    reset,
    flush,
    rnu_rou_if.slave upstream,
    rnu_rou_if.master downstream
);
  localparam int CountBits = $clog2(Width + 1);
  logic [CountBits-1:0] count;
  typedef logic [`RAPT_PC_BITS_OF(XLEN)-1:0] slot_pc_t;
  typedef logic [XLEN-1:0] slot_word_t;
  typedef logic [PLEN-1:0] slot_phys_t;
  `RAPT_RENAME_SLOT_TYPE(SlotT, UopT, slot_pc_t, slot_word_t, slot_phys_t)
  SlotT slot_q[Width];
  logic checkpoint_valid_q[Width];
  logic [CheckpointBits-1:0] checkpoint_q[Width];
`ifndef SYNTHESIS
  if (!(upstream.CheckpointBits == CheckpointBits
      && downstream.CheckpointBits == CheckpointBits)) begin : g_invalid_checkpoint_bits
    $error("Invalid rapt_operand_stage checkpoint width");
  end
`endif
  int consumed, accepted;
  assign downstream.empty = upstream.empty && count == 0;
  for (genvar s = 0; s < Width; s++) begin : g_output
    assign downstream.slot[s] = slot_q[s];
    assign downstream.checkpoint_valid[s] = checkpoint_valid_q[s];
    assign downstream.checkpoint[s] = checkpoint_q[s];
    assign downstream.valid[s] = !reset && !flush && int'(count) > s;
    assign upstream.ready[s] = !reset && !flush && consumed == int'(count);
  end
  always_comb begin
    consumed = 0;
    accepted = 0;
    for (int s = 0; s < Width; s++)
    if (s == consumed && downstream.valid[s] && downstream.ready[s]) consumed++;
    for (int s = 0; s < Width; s++)
    if (s == accepted && upstream.valid[s] && upstream.ready[s]) accepted++;
  end
  always_ff @(posedge clock) begin
    if (reset || flush) count <= '0;
    else begin
      count <= CountBits'(int'(count) - consumed + accepted);
      if (consumed == int'(count)) begin
        for (int s = 0; s < Width; s++)
        if (s < accepted) begin
          slot_q[s] <= upstream.slot[s];
          checkpoint_valid_q[s] <= upstream.checkpoint_valid[s];
          checkpoint_q[s] <= upstream.checkpoint[s];
        end
      end else if (consumed != 0) begin
        for (int s = 0; s < Width; s++)
        if (s + consumed < int'(count)) begin
          slot_q[s] <= slot_q[s+consumed];
          checkpoint_valid_q[s] <= checkpoint_valid_q[s+consumed];
          checkpoint_q[s] <= checkpoint_q[s+consumed];
        end
      end
    end
  end
  `RAPT_SVA(clock, reset, OPERAND_STAGE_CAPACITY, int'(count) <= Width)
endmodule
