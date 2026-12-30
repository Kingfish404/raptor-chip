`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

// Re-Order Unit (ROU) - rename skid + ROB dispatch steering + reorder buffer + commit.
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
    parameter bit ValidateCompletionInputs = 1'b0,
    parameter bit SeparateOperandWake = 1'b0,
    parameter bit RegisteredDrainCompletion = 1'b0,
    parameter bit CompactFpOperands = 1'b0,
    parameter bit RegisteredDispatchPayload = 1'b0,
    parameter logic [31:0] FpWritePorts = '1,
    parameter bit ShareVectorFpPort = 1'b0,
    parameter bit DerivedConstants = 1'b0,
    parameter bit TagOnlyDispatch = 1'b0,
    parameter bit DirectRenameInput = 1'b0,
    parameter bit DirectDispatch = 1'b0,
    parameter bit EarlyBranchRecovery = 1'b0,
    parameter bit FastBranchRewind = 1'b0
) (
`ifdef RAPT_V_EXTENSION
    input logic vector_fixed_pending,
    output logic vector_irq_wait,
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
    csr_bcast_if.in csr_bcast,
    input clint_timer_trap,
    input clint_sw_trap,
    input clint_ext_trap,
    input s_int_pending,
    input [`RAPT_XLEN-1:0] s_int_cause,
    rou_cmu_if.out rou_cmu,
    rou_csr_if.out rou_csr,
    rou_lsu_if.out rou_lsu,
    input logic dm_haltreq_i,
    rapt_debug_if.rou debug,
    output logic halted_o,
    output logic [`RAPT_PC_BITS_OF(XLEN)-1:0] halt_pc_o,
    output logic commit_fire_o,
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
  wire [PcW-1:0] trap_vector = `RAPT_PC_LEGALIZE(XLEN, PcW, csr_bcast.tvec);
  localparam logic [NumCompletions-1:0] ControlFlowPorts =
      NumCompletions'(rapt_pkg::completion_control_flow_mask(
      Cfg
  ));
  localparam int RBits = rapt_pkg::index_bits(ROB_SIZE);
  localparam int QBits = rapt_pkg::index_bits(IIQ_SIZE);
  localparam int SlotBits = rapt_pkg::index_bits(NumSlots);
  localparam int SpillBits = rapt_pkg::index_bits(OperandSpillEntries);
  localparam int unsigned ActiveSteerCandidates = ScanEntries - NumSlots;
  localparam int unsigned ActiveCandidateBits = rapt_pkg::index_bits(ActiveSteerCandidates);
  localparam int CommitSlotBits = rapt_pkg::index_bits(CommitWidth);
  localparam int CommitReadBits = rapt_pkg::index_bits(CommitWidth + 1);
  localparam int SkidCountBits = rapt_pkg::index_bits(RenameWidth + 1);
  localparam int BranchPortIdx = rapt_pkg::completion_branch_port(Cfg);
  localparam int PredictionReads = NumCompletions + NumSlots + int'(EarlyBranchRecovery);
  localparam int VectorFpPort = Cfg.integer_system_port;
  localparam int ScalarFpPort = rapt_pkg::completion_fpu_port(Cfg);
  localparam logic [31:0] FpFilePorts = ShareVectorFpPort
      ? FpWritePorts & ~(32'd1 << VectorFpPort) : FpWritePorts;
  localparam int FpSourceEntries = CompactFpOperands ? OperandSpillEntries : ROB_SIZE;
  localparam int FpSourceBits = rapt_pkg::index_bits(FpSourceEntries);
`ifdef RAPT_V_EXTENSION
  localparam bit ScalarRs1Port = 1;
`else
  localparam bit ScalarRs1Port = 0;
`endif

`ifndef SYNTHESIS
  if (!(rnu_rou.Width == RenameWidth && rou_cmu.Width == CommitWidth)) begin : g_invalid_config_3
    $error("Invalid rapt_rou configuration");
  end
  if (!(rnu_rou.CheckpointBits == CheckpointBits)) begin : g_invalid_config_7
    $error("Invalid rapt_rou configuration");
  end
`endif

  // ---- Core ROB state and retirement payload types ----
  logic [RBits-1:0] rob_head, rob_tail, h0, rob_head_next;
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
    logic atomic, drains_sq, fence_time, cbo, cbo_inval, fence_i_kind;
`ifndef SYNTHESIS
    logic difftest_skip;
`endif
  } retire_flags_t;
  retire_flags_t registered_flags[ROB_SIZE], allocation_flags[NumSlots], next_head[CommitWidth];
  retire_flags_t entry_next_flags[ROB_SIZE];
`ifdef RAPT_SVA_ACTIVE
  retire_flags_t reference_next[ROB_SIZE];
`endif
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CommitWidth-1:0] head_wb_q, head_trap_q, head_wen_q, head_control_flow_q;
  logic [CommitWidth-1:0] head_ras_op_q, head_mispredict_q, head_bpu_mispredict_q;
  logic [CommitWidth-1:0] head_drains_sq_q, head_special_non_trap_q;
  logic [CommitWidth-1:0] prefix_ready_q, prefix_store_q, prefix_drain_q;
  logic head_atomic_q, head_drain_q, head_fence_time_q, head_cbo_q, head_cbo_inval_q;
  logic head_fence_i_kind_q;
  logic [ROB_SIZE-1:0] rob_trap, rob_entry_executing, rob_entry_wb;
  logic [ROB_SIZE-1:0] rob_entry_busy  /* verilator public_flat_rd */;
  logic [ROB_SIZE-1:0] rob_dispatch_pending, rob_bpu_mispredict;
  logic [ROB_SIZE-1:0] rob_younger, rob_vector_mem_live, entry_allocate_hit, entry_complete_hit;
  logic [SlotBits-1:0] entry_allocate_lane[ROB_SIZE];
`ifdef RAPT_V_EXTENSION
  logic [ROB_SIZE-1:0] rob_vector_mem;
`endif
  logic rob_control_flow[ROB_SIZE], rob_ras_op[ROB_SIZE], rob_conditional[ROB_SIZE];
  logic rob_serializing[ROB_SIZE], rob_drains_sq[ROB_SIZE], rob_fence_time[ROB_SIZE];
  logic rob_cbo[ROB_SIZE], rob_cbo_inval[ROB_SIZE], rob_fence_i_kind[ROB_SIZE];
  logic rob_atomic[ROB_SIZE], rob_checkpoint_valid[ROB_SIZE];
  logic [SpillBits-1:0] rob_dp_spill[ROB_SIZE];
  logic [GenerationBits-1:0] rob_next_generation[ROB_SIZE], rob_owner_generation[ROB_SIZE];
  logic [CheckpointBits-1:0] rob_checkpoint[ROB_SIZE];
  logic [PLEN-1:0] rob_owner_prd[ROB_SIZE], rob_owner_prs[ROB_SIZE];
  logic [RLEN-1:0] rob_owner_rd[ROB_SIZE];
  rapt_pkg::execution_domain_t rob_domain[ROB_SIZE];
  /* verilator lint_on UNUSEDSIGNAL */
`ifdef RAPT_RVFI
  logic [XLEN-1:0] rvfi_mem_addr[ROB_SIZE], rvfi_mem_data[ROB_SIZE], rvfi_mem_result[ROB_SIZE];
`endif
`ifndef SYNTHESIS
  logic [XLEN-1:0] store_addr_witness[ROB_SIZE];
`endif

  typedef struct packed {rapt_pkg::execution_domain_t domain;} retire_schedule_t;
  typedef struct packed {logic atomic_sc;} retire_int_t;
  typedef struct packed {
    logic conditional, jump, indirect;
    rapt_pkg::tage_meta_t tage_meta;
    rapt_pkg::ras_action_t ras;
  } retire_branch_t;
  typedef struct packed {
    logic valid, ecall, ebreak, fence_i, fence, mret, sret;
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
    logic fetch_csr_change, c;
`ifdef RAPT_UOP_HAS_INST
    logic [31:0] inst;
`endif
`ifdef RAPT_RVFI
    logic [31:0] rvfi_inst;
`endif
    logic [PcW-1:1] pc;
  } retire_uop_t;
  /* verilator lint_off UNUSEDSIGNAL */
  retire_uop_t uop_pl[ROB_SIZE], youngest_uop, branch_uop, prior_branch_uop, store_uop;
  /* verilator lint_on UNUSEDSIGNAL */
  localparam int RetireDataBits = $bits(retire_uop_t) - $bits(retire_schedule_t);
  typedef logic [RetireDataBits-1:0] retire_data_t;
  retire_schedule_t retire_schedule[ROB_SIZE];
  retire_data_t retire_data[ROB_SIZE], retire_read_data[CommitWidth+1];
  retire_uop_t commit_uop[CommitWidth+1];
  logic [CommitSlotBits-1:0] branch_commit_slot, prior_branch_commit_slot, store_commit_slot;
  logic [RBits-1:0] retire_read_index[CommitWidth+1];
`ifdef RAPT_SVA_ACTIVE
  logic [11:0] retire_imm_shadow[ROB_SIZE];
`endif
  localparam int RetireBankWidth = NumSlots > CommitWidth ? NumSlots : CommitWidth;
  localparam int RetireBanks = 1 << $clog2(RetireBankWidth);
  localparam bit BankRetireData = ROB_SIZE % RetireBanks == 0;
`ifdef SYNTHESIS
  localparam bit RetireShadow = !BankRetireData;
`else
  localparam bit RetireShadow = 1'b1;
`endif

  typedef struct packed {
    rapt_pkg::completion_updates_t updates;
    logic mispredict, btaken, wen, trap, csr_wen, fp_flags_valid, skip;
    logic [4:0] fp_flags;
  } writeback_flags_t;
  writeback_flags_t port_flags[NumCompletions], entry_wb[ROB_SIZE];

  // ---- Control, skid, steering, FP, recovery & commit wires ----
  logic [11:0] serial_imm;
  logic serial_keep_fetch_q, serial_vector_q, serialize_in_flight, skid_replace, skid_empty;
  assign rename_buffer_empty_o = skid_empty;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [SkidCountBits-1:0] skid_count, skid_start;
`ifndef SYNTHESIS
  wire [QBits-1:0] uoq_head  /* verilator public_flat_rd */ = QBits'(int'(skid_start)
      + int'(skid_count));
  wire [QBits-1:0] uoq_tail  /* verilator public_flat_rd */ = QBits'(skid_start);
`endif
  /* verilator lint_on UNUSEDSIGNAL */
  logic [QBits-1:0] deq_index[NumSlots];
  logic [IIQ_SIZE-1:0] uoq_valid  /* verilator public_flat_rd */;
  UopT uoq_uops[IIQ_SIZE], fp_allocate_uop[NumSlots];
  rapt_pkg::tage_meta_t uoq_tage_meta[IIQ_SIZE];
  logic [PLEN-1:0] uoq_pr1[IIQ_SIZE], uoq_pr2[IIQ_SIZE], uoq_prd[IIQ_SIZE], uoq_prs[IIQ_SIZE];
  logic [XLEN-1:0] uoq_op1[IIQ_SIZE], uoq_op2[IIQ_SIZE];
  logic uoq_checkpoint_valid[IIQ_SIZE];
  logic [CheckpointBits-1:0] uoq_checkpoint[IIQ_SIZE];
  logic enq_fire[RenameWidth], deq_fire[NumSlots], commit_fire[CommitWidth];
  /* verilator lint_off UNUSEDSIGNAL */
  logic endpoint_fire[ScanEntries], steer_oldest_blocked;
  int unsigned endpoint_count, steer_candidate_count, steer_bypass_count;
  rapt_pkg::dispatch_stop_t dispatch_stop;
  /* verilator lint_on UNUSEDSIGNAL */
  int unsigned enqueue_count, dispatch_count, commit_count;
  logic admission_present[NumSlots], admission_rob_available[NumSlots], admission_serial[NumSlots];
  logic
      admission_eligible[NumSlots], allocation_zero_elim[NumSlots], spill_allocate_ready[NumSlots];
  logic [SpillBits-1:0] spill_allocate_index[NumSlots], spill_read_index_slot[NumSlots];
  logic [RBits-1:0] active_dispatch_index[ActiveSteerCandidates];
  logic active_endpoint_fire[ActiveSteerCandidates];
  logic [ActiveCandidateBits-1:0] active_slot[NumSlots];
  SlotT allocation[NumSlots];
  retire_data_t allocation_retire_data[NumSlots];
  CompletionT fp_file_wake[NumCompletions];
  logic [GenerationBits-1:0] fp_allocate_generation[NumSlots];
  logic fp_allocate_ready[NumSlots], fp_checkpoint_valid[NumSlots];
  logic [CheckpointBits-1:0] fp_checkpoint[NumSlots];
  logic [FpSourceBits-1:0] fp_source_write_index[NumSlots], fp_source_read_index[NumSlots];
  rapt_pkg::fp_sources_t fp_alloc_source[NumSlots], fp_resident_source[NumSlots];
  rapt_pkg::fp_sources_t fp_source[NumSlots+1];
  logic [2:0] fp_used[NumSlots+1], fp_disp_used[NumSlots];
  logic [2:0][63:0] fp_value[NumSlots+1], fp_disp_value[NumSlots];
  rapt_pkg::fp_wait_t [2:0] fp_wait[NumSlots+1], fp_disp_wait[NumSlots];
  logic fp_commit_valid[CommitWidth], fp_retire_valid[CommitWidth];
  logic [4:0] fp_scalar_address;
  logic [63:0] fp_scalar_value;
  logic head0_valid, head0_flush, flush_pipe, flush_apply, rob_full_r;
  // Difftest injects an interrupt on delivery, after any fixed-point drain.
  logic recieved_trap  /* verilator public_flat_rd */;
  logic rob_empty  /* verilator public_flat_rd */;
  logic recieved_sw_trap  /* verilator public */;
  logic [XLEN-1:0] trap_cause  /* verilator public */;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [PcW-1:0] trap_pc, commit_npc_q, flush_target_r, youngest_npc, recovery_target;
  logic [PcW-1:0] commit_npc[CommitWidth], alloc_next_pc[NumSlots];
  logic async_trap_pending, oldest_exception_valid, fast_rewind_fire, fp_commit_dirty;
  // Preserve the sampled interrupt and its resume PC while older fixed-point
  // results drain. Do not authorize the next vector instruction in this gap.
  logic interrupt_q;
`ifdef RAPT_V_EXTENSION
  wire fixed_busy = rapt_pkg::VectorViqEntries > 1 && vector_fixed_pending;
  assign vector_irq_wait = interrupt_q && fixed_busy;
`else
  wire fixed_busy = 1'b0;
`endif
  assign recieved_trap = interrupt_q && !fixed_busy;
  wire hold_retirement = fixed_busy && (interrupt_q || head_trap_q[0] || serialize_in_flight);
  logic [XLEN-1:0] async_trap_cause, oldest_exception_tval;
  logic [RBits-1:0] oldest_exception_owner, recovery_owner;
  logic [5:0] oldest_exception_cause;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] oldest_exception_gpaddr;
  logic oldest_exception_gptw, oldest_exception_explicit_guest;
`endif
  logic [CheckpointBits-1:0] prediction_index[PredictionReads];
  logic [PcW-1:0] prediction[PredictionReads], prediction_cf[NumCompletions], prediction_early;
  logic [CheckpointBits-1:0] prediction_index_cf[NumCompletions], prediction_index_early;
`ifndef SYNTHESIS
  logic [PcW-1:1] predicted_npc[CheckpointEntries];
  logic predicted_taken[CheckpointEntries];
`endif
  logic completion_mispredict[NumCompletions], completion_valid[NumCompletions];
  logic recovery_pending, recovery_taken, recovery_owner_current, recovery_announced;
  logic [GenerationBits-1:0] recovery_generation;
  logic [RBits-1:0] youngest_commit, store_commit, second_store_commit, branch_commit;
  logic second_store_valid, prior_branch_commit_valid, store_commit_valid, branch_commit_valid;
  logic commit_branch_mispredict;
  logic pmu_enqueue_ready  /* verilator public_flat_rd */;
  /* verilator lint_on UNUSEDSIGNAL */
  logic commit_trap  /* verilator public_flat_rd */;
  logic pmu_recovery_redirect  /* verilator public_flat_rd */;
  assign commit_trap = head_trap_q[0];
  assign pmu_enqueue_ready = rnu_rou.ready[0];
  assign pmu_recovery_redirect = recovery.redirect_valid;

  assign h0 = rob_head;
  assign youngest_uop = commit_uop[commit_count!=0?commit_count-1 : 0];
  assign branch_uop = commit_uop[CommitReadBits'(branch_commit_slot)];
  assign prior_branch_uop = commit_uop[CommitReadBits'(prior_branch_commit_slot)];
  assign store_uop = commit_uop[CommitReadBits'(store_commit_slot)];
`ifdef RAPT_V_EXTENSION
  assign fp_scalar_address = fp_scalar_rs1_addr;
  assign fp_scalar_rs1_data = fp_scalar_value;
`else
  assign fp_scalar_address = '0;
`endif

  always_ff @(posedge clock)
    rob_empty <= reset || flush_pipe || next_head[0].state == rapt_pkg::ROB_CM;
  `RAPT_SVA(clock, reset, ROB_EMPTY_MATCHES_WINDOW, rob_empty == !(|rob_entry_busy))

  // ---- Debug halt / step / resume control & async interrupts ----
  logic debug_halt_flushed, debug_halt_flush, debug_drain_req, head_drain_prev_q;
  logic debug_stop_q, debug_step_issued_q, debug_resume_q;
  logic [2:0] debug_cause_q;
  logic debug_halt, debug_resume_flush, debug_ebreak, debug_ebreak_enabled;
  assign debug_halt = dm_haltreq_i || debug_stop_q;
  assign debug_resume_flush = debug.enable && debug.resume_valid && halted_o && !debug_resume_q;
  assign debug.resume_ack = debug_resume_q;
  assign debug.prv = csr_bcast.priv;
  assign debug.virt = csr_bcast.virt;
  assign debug.fetch_block = debug.enable && (debug_stop_q || debug_step_issued_q);
  assign debug.cause = debug_stop_q ? debug_cause_q : 3'd3;
  assign debug_ebreak_enabled = debug.enable && (csr_bcast.priv == `RAPT_PRIV_M
      ? debug.ebreak[2] : csr_bcast.priv == `RAPT_PRIV_S ? debug.ebreak[1] : debug.ebreak[0]);
  wire debug_trigger = commit_fire[0] && head_trap_q[0] && oldest_exception_valid
      && oldest_exception_cause == 6'(`RAPT_CAUSE_BREAKPOINT) && debug.enable;
  wire debug_break_entry = debug_ebreak || debug_trigger;
  assign debug_ebreak = commit_fire[0] && !head_trap_q[0]
      && commit_uop[0].execute.sys.ebreak && debug_ebreak_enabled;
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
      debug_resume_q <= debug_resume_flush;
      if (debug_resume_flush) begin
        debug_stop_q <= 1'b0;
        debug_step_issued_q <= 1'b0;
      end else begin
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
      : clint_ext_trap ? XLEN'(`RAPT_CAUSE_MEI) | (XLEN'(1) << (XLEN-1))
      : clint_sw_trap ? XLEN'(`RAPT_CAUSE_MSI) | (XLEN'(1) << (XLEN-1))
      : clint_timer_trap ? XLEN'(`RAPT_CAUSE_MTI) | (XLEN'(1) << (XLEN-1)) : s_int_cause;

  // ---- Helper functions ----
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

  function automatic logic fetch_csr_changes(input logic [11:0] addr);
    return addr == `RAPT_CSR_SATP___ || addr ==
    `RAPT_CSR_MENVCFG
    || addr == `RAPT_CSR_VSATP____ || addr ==
    `RAPT_CSR_HGATP
    || addr == `RAPT_CSR_HENVCFG || addr == `RAPT_CSR_HSTATUS || addr ==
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

  function automatic logic fetch_uop_changes(input logic [RBits-1:0] idx);
    /* verilator lint_off UNUSEDSIGNAL */
    retire_uop_t u;
    /* verilator lint_on UNUSEDSIGNAL */
    u = commit_uop[0];
    return rob_entry[idx].trap || u.execute.sys.ecall || u.execute.sys.ebreak
        || u.execute.sys.mret || u.execute.sys.sret || u.execute.sys.fence_i
        || (rob_entry[idx].csr_wen && u.fetch_csr_change);
  endfunction

  // ---- ROB views, completion controller & recovery dispatch mask ----
  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_retire_view
    assign rob_domain[e] = retire_schedule[e].domain;
    assign uop_pl[e] = {retire_schedule[e], retire_data[e]};
  end
`ifdef RAPT_V_EXTENSION
  assign rob_vector_mem_live = rob_entry_busy & rob_vector_mem;
`else
  assign rob_vector_mem_live = '0;
`endif

  rapt_rou_completion_ctrl #(
      .CompletionT(CompletionT),
      .WritebackFlagsT(writeback_flags_t),
      .ROB_SIZE(ROB_SIZE),
      .NumCompletions(NumCompletions),
      .GenerationBits(GenerationBits),
      .PLEN(PLEN),
      .RLEN(RLEN),
      .ControlFlowPorts(ControlFlowPorts),
      .ValidateCompletionInputs(ValidateCompletionInputs)
  ) u_completion_ctrl (
      .*
  );

  // ---- Rename unpack, skid buffer & prediction file ----
  UopT rnu_uop[RenameWidth];
  rapt_pkg::tage_meta_t rnu_tage_meta[RenameWidth];
  logic [PLEN-1:0] rnu_pr1[RenameWidth], rnu_pr2[RenameWidth];
  logic [PLEN-1:0] rnu_prd[RenameWidth], rnu_prs[RenameWidth];
  logic [XLEN-1:0] rnu_op1[RenameWidth], rnu_op2[RenameWidth];
  logic [PcW-1:1] pred_write_pnpc[RenameWidth];
  logic pred_write_taken[RenameWidth];
  for (genvar s = 0; s < RenameWidth; s++) begin : g_rnu_unpack
    assign rnu_uop[s] = rnu_rou.slot[s].uop;
    assign rnu_tage_meta[s] = rnu_rou.slot[s].tage_meta;
    assign rnu_pr1[s] = rnu_rou.slot[s].pr1;
    assign rnu_pr2[s] = rnu_rou.slot[s].pr2;
    assign rnu_prd[s] = rnu_rou.slot[s].prd;
    assign rnu_prs[s] = rnu_rou.slot[s].prs;
    assign rnu_op1[s] = rnu_rou.slot[s].op1;
    assign rnu_op2[s] = rnu_rou.slot[s].op2;
    assign pred_write_pnpc[s] = rnu_rou.slot[s].pnpc[PcW-1:1];
    assign pred_write_taken[s] = rnu_rou.slot[s].uop.execute.branch.predicted_taken;
  end

  rapt_rou_rename_skid #(
      .UopT(UopT),
      .RenameWidth(RenameWidth),
      .NumSlots(NumSlots),
      .IIQ_SIZE(IIQ_SIZE),
      .XLEN(XLEN),
      .PLEN(PLEN),
      .CheckpointBits(CheckpointBits),
      .DirectRenameInput(DirectRenameInput)
  ) u_rename_skid (
      .debug_step(debug.step),
      .rnu_valid(rnu_rou.valid),
      .rnu_checkpoint_valid(rnu_rou.checkpoint_valid),
      .rnu_checkpoint(rnu_rou.checkpoint),
      .*
  );

  rapt_rou_alloc #(
      .SlotT(SlotT),
      .UopT(UopT),
      .RetireFlagsT(retire_flags_t),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .RenameWidth(RenameWidth),
      .SteerCandidates(SteerCandidates),
      .IIQ_SIZE(IIQ_SIZE),
      .NumCompletions(NumCompletions),
      .NumDependencies(NumDependencies),
      .PLEN(PLEN),
      .GenerationBits(GenerationBits),
      .CheckpointEntries(CheckpointEntries),
      .XLEN(XLEN),
      .DirectRenameInput(DirectRenameInput),
      .DirectDispatch(DirectDispatch),
      .EarlyBranchRecovery(EarlyBranchRecovery)
  ) u_alloc (
      .*
  );

  rapt_rou_prediction_file #(
      .RenameWidth(RenameWidth),
      .CheckpointEntries(CheckpointEntries),
      .PredictionReads(PredictionReads),
      .PcW(PcW)
  ) u_prediction_file (
      .write_en(enq_fire),
      .write_checkpoint_valid(rnu_rou.checkpoint_valid),
      .write_checkpoint(rnu_rou.checkpoint),
      .write_pnpc(pred_write_pnpc),
      .write_taken(pred_write_taken),
      .read_index(prediction_index),
`ifndef SYNTHESIS
      .predicted_npc_o(predicted_npc),
      .predicted_taken_o(predicted_taken),
`endif
      .*
  );

  // ---- Branch recovery, admission, FP register file & dispatch steering ----
  rapt_rou_recovery #(
      .CompletionT(CompletionT),
      .ROB_SIZE(ROB_SIZE),
      .NumCompletions(NumCompletions),
      .GenerationBits(GenerationBits),
      .CheckpointEntries(CheckpointEntries),
      .PcW(PcW),
      .ControlFlowPorts(ControlFlowPorts),
      .BranchPortIdx(BranchPortIdx),
      .DirectDispatch(DirectDispatch),
      .DirectRenameInput(DirectRenameInput),
      .EarlyBranchRecovery(EarlyBranchRecovery),
      .FastBranchRewind(FastBranchRewind)
  ) u_recovery (
      .debug_resume_pc(debug.resume_pc),
      .debug_step(debug.step),
      .head0_trap(head_trap_q[0]),
      .head0_atomic(rob_atomic[h0]),
      .*
  );

  rapt_rou_fp_ctrl #(
      .UopT(UopT),
      .CompletionT(CompletionT),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .CommitWidth(CommitWidth),
      .NumCompletions(NumCompletions),
      .IIQ_SIZE(IIQ_SIZE),
      .OperandSpillEntries(OperandSpillEntries),
      .ActiveSteerCandidates(ActiveSteerCandidates),
      .GenerationBits(GenerationBits),
      .CheckpointEntries(CheckpointEntries),
      .FpWritePorts(FpWritePorts),
      .ShareVectorFpPort(ShareVectorFpPort),
      .VectorFpPort(VectorFpPort),
      .ScalarFpPort(ScalarFpPort),
      .CompactFpOperands(CompactFpOperands),
      .SeparateOperandWake(SeparateOperandWake),
      .DirectDispatch(DirectDispatch)
  ) u_fp_ctrl (
      .*
  );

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

  rapt_rou_dispatch_steer #(
      .SlotT(SlotT),
      .UopT(UopT),
      .CompletionT(CompletionT),
      .NumSlots(NumSlots),
      .ScanEntries(ScanEntries),
      .SteerCandidates(SteerCandidates),
      .ROB_SIZE(ROB_SIZE),
      .OperandSpillEntries(OperandSpillEntries),
      .NumCompletions(NumCompletions),
      .NumDependencies(NumDependencies),
      .PLEN(PLEN),
      .GenerationBits(GenerationBits),
      .XLEN(XLEN),
      .SeparateOperandWake(SeparateOperandWake),
      .RegisteredDispatchPayload(RegisteredDispatchPayload),
      .TagOnlyDispatch(TagOnlyDispatch),
      .DerivedConstants(DerivedConstants),
      .DirectDispatch(DirectDispatch)
  ) u_dispatch_steer (
      .serial_can_enter(rob_empty),
      .rob_entry_generation(rob_owner_generation),
      .rob_entry_prs(rob_owner_prs),
      .rob_entry_prd(rob_owner_prd),
      .fp_value(fp_disp_value),
      .fp_wait(fp_disp_wait),
      .fp_used(fp_disp_used),
      .*
  );

  // ---- Enqueue handshakes & retirement metadata banks ----
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_retire_data
    assign allocation_retire_data[s] = RetireDataBits'(compact_retire_uop(
        allocation[s].uop, uoq_tage_meta[deq_index[s]]
    ));
  end

  if (DirectRenameInput && RenameWidth == NumSlots) begin : g_direct_enqueue
    for (genvar s = 0; s < RenameWidth; s++) begin : g_lane
      assign rnu_rou.ready[s] = deq_fire[s];
      assign enq_fire[s] = deq_fire[s];
    end
  end else begin : g_skid_enqueue
    for (genvar s = 0; s < RenameWidth; s++) begin : g_enqueue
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

  if (BankRetireData) begin : g_retire_banks
    localparam int Rows = ROB_SIZE / RetireBanks;
    localparam int RowBits = rapt_pkg::index_bits(Rows);
    wire [RowBits-1:0] head_row = RowBits'(int'(rob_head) / RetireBanks);
    wire [RowBits-1:0] next_row = RowBits'((int'(head_row) + 1) % Rows);
    retire_data_t bank_row_lo[RetireBanks], bank_row_hi[RetireBanks];
    for (genvar c = 0; c <= CommitWidth; c++) begin : g_select_bank
      assign retire_read_data[c] = c == RetireBanks
          ? bank_row_hi[int'(retire_read_index[c])%RetireBanks]
          : bank_row_lo[int'(retire_read_index[c])%RetireBanks];
    end
    for (genvar b = 0; b < RetireBanks; b++) begin : g_bank
      retire_data_t data[Rows], write_data;
      logic write_valid;
      logic [RowBits-1:0] write_row;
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
          if (int'(rob_alloc[s]) % RetireBanks == b) begin
            write_row   = RowBits'(int'(rob_alloc[s]) / RetireBanks);
            write_data  = allocation_retire_data[s];
            write_valid = deq_fire[s];
          end
        end
      end
      always_ff @(posedge clock) if (write_valid) data[write_row] <= write_data;
      wire wrapped = b < int'(rob_head) % RetireBanks;
      assign bank_row_lo[b] = data[wrapped?next_row : head_row];
      assign bank_row_hi[b] = data[next_row];
    end
  end
`ifdef SYNTHESIS
  if (BankRetireData) begin : g_retire_shadow_unused
    for (genvar e = 0; e < ROB_SIZE; e++) begin : g_zero
      assign retire_data[e] = '0;
    end
  end
`endif

  // ---- Serialized system metadata, exception tracker & commit window ----
  always_ff @(posedge clock) begin
    if (reset || flush_pipe) serialize_in_flight <= 1'b0;
    else begin
      if (serialize_in_flight && (rob_empty || commit_fire[0])) serialize_in_flight <= 1'b0;
      for (int s = 0; s < NumSlots; s++)
      if (deq_fire[s] && admission_serial[s]) serialize_in_flight <= 1'b1;
    end
  end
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

  rapt_rou_exception_tracker #(
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .NumCompletions(NumCompletions),
      .IntegerSystemPort(Cfg.integer_system_port),
      .SlotT(SlotT),
      .CompletionT(CompletionT),
      .XLEN(XLEN)
  ) u_exception_tracker (
      .*
  );

  rapt_rou_commit_window #(
      .RetireFlagsT(retire_flags_t),
      .UopT(UopT),
      .CompletionT(CompletionT),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .CommitWidth(CommitWidth),
      .ActiveSteerCandidates(ActiveSteerCandidates),
      .NumCompletions(NumCompletions),
      .ControlFlowPorts(ControlFlowPorts),
      .DirectDispatch(DirectDispatch),
      .RegisteredDrainCompletion(RegisteredDrainCompletion)
  ) u_commit_window (
      .alloc_uop(fp_allocate_uop),
      .sq_ready(rou_lsu.sq_ready),
      .sq_empty(rou_lsu.sq_empty),
      .debug_step(debug.step),
      .*
  );
  assign flush_pipe = head0_flush || debug_halt_flush || debug_resume_flush;

  // ---- ROB head/tail pointers & interrupt capture ----
  always_ff @(posedge clock) begin
    if (reset || flush_pipe) begin
      rob_head <= '0;
      rob_tail <= '0;
      interrupt_q <= 1'b0;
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
      if (!interrupt_q && (commit_count != 0 || rob_empty)) begin
        interrupt_q <= async_trap_pending && !(debug.step && commit_count != 0);
        recieved_sw_trap <= clint_sw_trap;
        if (async_trap_pending) trap_cause <= async_trap_cause;
        trap_pc <= commit_count != 0 ? rou_cmu.next_pc : commit_npc_q;
      end
    end
  end

  // ---- Per-entry ROB state array ----
  rapt_rou_entry_flags #(
      .RetireFlagsT(retire_flags_t),
      .WritebackFlagsT(writeback_flags_t),
      .CompletionT(CompletionT),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .CommitWidth(CommitWidth),
      .NumCompletions(NumCompletions),
      .ActiveSteerCandidates(ActiveSteerCandidates),
      .DirectDispatch(DirectDispatch)
  ) u_entry_flags (
      .*
  );

`ifdef RAPT_ROB_NPC_SHADOW
  logic [PcW-1:1] allocation_seq_npc[NumSlots];
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_seq_npc
    assign allocation_seq_npc[s] = allocation[s].uop.pc[PcW-1:1]
        + (allocation[s].uop.c ? (PcW-1)'(1) : (PcW-1)'(2));
  end
`endif

  for (genvar entry = 0; entry < ROB_SIZE; entry++) begin : g_rob_state
    localparam int CompleteBits = rapt_pkg::index_bits(NumCompletions);
    logic allocate_hit, complete_hit;
    logic [SlotBits-1:0] allocate_lane;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [CompleteBits-1:0] complete_lane;
    /* verilator lint_on UNUSEDSIGNAL */
    if (NumSlots == 1) begin : g_single_lane
      assign allocate_lane = '0;
    end else if (ROB_SIZE % (2 ** SlotBits) == 0) begin : g_banked_lane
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
      for (int s = 0; s < NumSlots; s++)
      if (deq_fire[s] && int'(rob_alloc[s]) == entry) allocate_hit = 1'b1;
      complete_hit  = 1'b0;
      complete_lane = '0;
      for (int p = 0; p < NumCompletions; p++) begin
        if (completion_valid[p] && int'(completion[p].dest) == entry) begin
          complete_hit  = 1'b1;
          complete_lane = CompleteBits'(p);
        end
      end
    end
    assign entry_allocate_hit[entry] = allocate_hit;
    assign entry_allocate_lane[entry] = allocate_lane;
    assign entry_complete_hit[entry] = complete_hit;
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_ALLOCATION_LANE_IDENTITY, allocate_hit,
                    deq_fire[allocate_lane] && int'(rob_alloc[allocate_lane]) == entry)
`ifdef RAPT_SVA_ACTIVE
    assign reference_next[entry] = entry_next_flags[entry];
`endif
    always_ff @(posedge clock) begin
      rob_entry[entry].trap <= entry_next_flags[entry].trap;
      rob_entry[entry].wen <= entry_next_flags[entry].wen;
      rob_control_flow[entry] <= entry_next_flags[entry].control_flow;
      rob_ras_op[entry] <= entry_next_flags[entry].ras_op;
      rob_serializing[entry] <= entry_next_flags[entry].serializing;
      rob_entry[entry].mispredict <= entry_next_flags[entry].mispredict;
      rob_atomic[entry] <= entry_next_flags[entry].atomic;
      rob_entry[entry].state <= entry_next_flags[entry].state;
      if (allocate_hit) begin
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
        retire_schedule[entry].domain <= allocation[allocate_lane].uop.schedule.domain;
        if (RetireShadow) retire_data[entry] <= allocation_retire_data[allocate_lane];
`ifdef RAPT_SVA_ACTIVE
        retire_imm_shadow[entry] <= allocation[allocate_lane].uop.imm[11:0];
`endif
        rob_dp_spill[entry] <= spill_allocate_index[allocate_lane];
      end
      if (complete_hit) begin
`ifdef RAPT_ROB_NPC_SHADOW
        rob_entry[entry].npc <= completion[complete_lane].npc[PcW-1:1];
`endif
        rob_entry[entry].difftest_skip <= entry_wb[entry].skip;
      end
      if (entry_wb[entry].updates.control_flow) begin
        rob_entry[entry].btaken <= entry_wb[entry].btaken;
        rob_bpu_mispredict[entry] <= entry_wb[entry].mispredict;
      end
      if (entry_wb[entry].updates.system_state) begin
        rob_entry[entry].csr_wen <= entry_wb[entry].csr_wen;
        rob_entry[entry].fp_flags_valid <= entry_wb[entry].fp_flags_valid;
        rob_entry[entry].fp_flags <= entry_wb[entry].fp_flags;
      end
      for (int p = 0; p < NumCompletions; p++) begin
        if (completion_valid[p] && int'(completion[p].dest) == entry) begin
`ifdef RAPT_RVFI
          if (completion[p].updates.memory) begin
            rvfi_mem_addr[entry]   <= completion[p].tval;
            rvfi_mem_data[entry]   <= completion[p].sq_wdata;
            rvfi_mem_result[entry] <= completion[p].result;
          end
`endif
          if (completion[p].updates.exception) begin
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
      if (fast_rewind_fire && (rob_younger[entry] || entry == int'(recovery_owner)))
        rob_checkpoint_valid[entry] <= 1'b0;
      if (fast_rewind_fire && rob_younger[entry]) rob_bpu_mispredict[entry] <= 1'b0;
      if (reset || flush_pipe) begin
        rob_checkpoint_valid[entry] <= 1'b0;
        rob_bpu_mispredict[entry] <= 1'b0;
      end
    end
  end

  // ---- Per-slot commit events & architectural commit output stage ----
  logic commit_fp_flags_valid[CommitWidth];
  logic [4:0] commit_fp_flags[CommitWidth];
  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_event
    assign commit_fp_flags_valid[c] = rob_entry[commit_index[c]].fp_flags_valid;
    assign commit_fp_flags[c] = rob_entry[commit_index[c]].fp_flags;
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

`ifndef SYNTHESIS
  wire [XLEN-1:0] store_addr_witness_0 = store_addr_witness[store_commit];
  wire [XLEN-1:0] store_addr_witness_1 = store_addr_witness[second_store_commit];
`else
  wire [XLEN-1:0] store_addr_witness_0 = '0;
  wire [XLEN-1:0] store_addr_witness_1 = '0;
`endif

  rapt_rou_commit_out #(
      .RetireUopT(retire_uop_t),
      .CompletionT(CompletionT),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .CommitWidth(CommitWidth),
      .NumCompletions(NumCompletions),
      .SystemPort(Cfg.integer_system_port),
      .GenerationBits(GenerationBits),
      .XLEN(XLEN)
  ) u_commit_out (
      .h0_generation(rob_entry[h0].generation),
      .h0_csr_wen(rob_entry[h0].csr_wen),
      .h0_atomic(rob_atomic[h0]),
      .branch_btaken(rob_entry[branch_commit].btaken),
      .store_trap(rob_entry[store_commit].trap),
      .youngest_trap(rob_entry[youngest_commit].trap),
      .head0_fetch_changes(fetch_uop_changes(h0)),
      .head_trap_q0(head_trap_q[0]),
      .debug_enable(debug.enable),
      .debug_step(debug.step),
      .debug_resume_pc(debug.resume_pc),
      .debug_resume_prv(debug.resume_prv),
      .debug_resume_virt(debug.resume_virt),
      .debug_stopcount(debug.stopcount),
      .debug_csr_sel(debug.csr_sel),
      .debug_csr_we(debug.csr_we),
      .debug_reg_addr(debug.reg_addr),
      .debug_reg_wdata(debug.reg_wdata),
      .cmu_next_pc(rou_cmu.next_pc),
      .cmu_tage_meta(rou_cmu.tage_meta),
      .cmu_prior_tage_meta(rou_cmu.prior_tage_meta),
      .cmu_branch_target_pc(rou_cmu.branch_target_pc),
      .cmu_ben(rou_cmu.ben),
      .cmu_jen(rou_cmu.jen),
      .cmu_jren(rou_cmu.jren),
      .cmu_btaken(rou_cmu.btaken),
      .cmu_atomic_sc(rou_cmu.atomic_sc),
      .cmu_fence_i(rou_cmu.fence_i),
      .cmu_fence_time(rou_cmu.fence_time),
      .cmu_sfence_valid(rou_cmu.sfence_valid),
      .cmu_sfence_all_vpn(rou_cmu.sfence_all_vpn),
      .cmu_sfence_all_asid(rou_cmu.sfence_all_asid),
      .cmu_sfence_vpn(rou_cmu.sfence_vpn),
      .cmu_sfence_asid(rou_cmu.sfence_asid),
      .cmu_cbo_inval(rou_cmu.cbo_inval),
      .cmu_cbo_block(rou_cmu.cbo_block),
      .cmu_flush_pipe(rou_cmu.flush_pipe),
      .cmu_flush_redirect(rou_cmu.flush_redirect),
      .cmu_fetch_context_stable(rou_cmu.fetch_context_stable),
      .cmu_redirect_pc(rou_cmu.redirect_pc),
      .cmu_time_trap(rou_cmu.time_trap),
      .cmu_data_context_change(rou_cmu.data_context_change),
      .cmu_rob_head(rou_cmu.rob_head),
      .*
  );

  // ---- PMU observability & cross-module SVA contracts ----
  /* verilator lint_off UNUSEDSIGNAL */
  logic pmu_branch_flush, pmu_nonbranch_flush;
  logic pmu_sq_stall  /* verilator public_flat_rd */;
  /* verilator lint_on UNUSEDSIGNAL */
  assign pmu_branch_flush = commit_branch_mispredict;
  assign pmu_nonbranch_flush = flush_pipe && !pmu_branch_flush;
  assign pmu_sq_stall = rob_entry_busy[h0] && rob_entry[h0].state == rapt_pkg::ROB_WB
      && rob_entry[h0].wen && !rou_lsu.sq_ready;
`ifndef SYNTHESIS
  localparam int NumDomains = Cfg.execution_domains;
  /* verilator lint_off UNUSEDSIGNAL */
  rapt_pkg::dispatch_stop_t pmu_dispatch_reason  /* verilator public_flat_rd */;
  logic [31:0] pmu_dispatch_count  /* verilator public_flat_rd */;
  logic [31:0] pmu_dispatch_stop_domain  /* verilator public_flat_rd */;
  logic [31:0] pmu_steer_candidates  /* verilator public_flat_rd */;
  logic [31:0] pmu_steer_accepted  /* verilator public_flat_rd */;
  logic [31:0] pmu_steer_bypass  /* verilator public_flat_rd */;
  logic [31:0] pmu_steer_pending  /* verilator public_flat_rd */;
  logic [31:0] pmu_steer_blocked_domain  /* verilator public_flat_rd */;
  logic [31:0] pmu_steer_pending_domain[NumDomains]  /* verilator public_flat_rd */;
  logic pmu_steer_oldest_blocked  /* verilator public_flat_rd */;
  logic pmu_cf_head_busy  /* verilator public_flat_rd */;
  logic pmu_cf_head_waiting  /* verilator public_flat_rd */;
  logic [4:0] pmu_cf_events[ROB_SIZE]  /* verilator public_flat_rd */;
  logic [31:0] pmu_cf_head_domain  /* verilator public_flat_rd */;
  logic pmu_head_busy  /* verilator public_flat_rd */;
  logic [1:0] pmu_head_state  /* verilator public_flat_rd */;
  logic [31:0] pmu_head_domain  /* verilator public_flat_rd */;
  logic pmu_head_store_wait  /* verilator public_flat_rd */;
  logic pmu_head_drain_wait  /* verilator public_flat_rd */;
  /* verilator lint_on UNUSEDSIGNAL */
  rapt_rou_pmu #(
      .UopT(UopT),
      .RetireFlagsT(retire_flags_t),
      .CompletionT(CompletionT),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .CommitWidth(CommitWidth),
      .NumCompletions(NumCompletions),
      .NumDomains(NumDomains)
  ) u_pmu (
      .alloc_uop(fp_allocate_uop),
      .candidate0_valid(candidate_valid[0]),
      .candidate0_domain(candidate_domain[0]),
      .h0_state(rob_entry[h0].state),
      .h0_wen(rob_entry[h0].wen),
      .h0_drains_sq(rob_drains_sq[h0]),
      .h0_domain(commit_uop[0].schedule.domain),
      .sq_ready(rou_lsu.sq_ready),
      .sq_empty(rou_lsu.sq_empty),
      .*
  );
`endif

`ifdef RAPT_SVA_ACTIVE
  rapt_rou_sva #(
      .SlotT(SlotT),
      .UopT(UopT),
      .CompletionT(CompletionT),
      .RetireFlagsT(retire_flags_t),
      .RetireUopT(retire_uop_t),
      .ROB_SIZE(ROB_SIZE),
      .NumSlots(NumSlots),
      .ScanEntries(ScanEntries),
      .CommitWidth(CommitWidth),
      .NumCompletions(NumCompletions),
      .IIQ_SIZE(IIQ_SIZE),
      .PcW(PcW),
      .BranchPortIdx(BranchPortIdx),
      .RegisteredDrainCompletion(RegisteredDrainCompletion),
      .EarlyBranchRecovery(EarlyBranchRecovery)
  ) u_sva (
      .commit_uop0(commit_uop[0]),
      .enq_fire0(enq_fire[0]),
      .recovery_redirect_valid(recovery.redirect_valid),
      .debug_step(debug.step),
      .debug_resume_ack(debug.resume_ack),
      .debug_resume_pc(debug.resume_pc),
      .rou_csr_valid(rou_csr.valid),
      .rou_cmu_slot0_valid(rou_cmu.slot[0].valid),
      .sq_empty(rou_lsu.sq_empty),
      .fp_retire_valid0(fp_retire_valid[0]),
      .*
  );
`endif
endmodule
