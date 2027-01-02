`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"
`include "rapt_soc_if.svh"
`include "rapt_dpi_c.svh"

`undef RAPT_BACKEND_VM_BRIDGE
`ifdef RAPT_V_EXTENSION
`define RAPT_BACKEND_VM_BRIDGE
`elsif RAPT_H_EXTENSION
`define RAPT_BACKEND_VM_BRIDGE
`endif

// Backend composition: rename/checkpoints, ROB, dispatch, operand storage,
// issue/execute, completion ownership, LSU/SQ and precise retirement remain
// in one synthesis block. Only decoded uops and memory/control contracts cross.
module rapt_backend #(
    parameter int XLEN = `RAPT_XLEN,
    // Standalone users may supply live idle; the core supplies held completion.
    parameter bit RegisteredDrainCompletion = 1'b0,
    parameter bit CompactFpOperands = 1'b0,
    parameter bit RegisteredDispatchPayload = 1'b0,
    // Rename slots carry rapt_pkg::derive_op* selectors, not constant values.
    parameter bit DerivedConstants = 1'b0,
    parameter bit LocalIntegerWake = 1'b0,
    parameter bit LocalMemoryWake = 1'b0,
    // Keep FP-to-FP queue capture live when the FP broadcast is registered.
    parameter bit LocalFpWake = 1'b0,
    // Reuse the ownership-checked completion register for selected wake ports.
    parameter logic [rapt_pkg::CompletionPorts-1:0] RegisteredOperandWakePorts = '0,
    parameter bit WithCoherentDma = 0
) (
    input logic clock,
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic data_idle_i,
    input logic writeback_done,
    output logic writeback_drain,
    output logic writeback_clean,
    output logic writeback_cbo,
    output logic writeback_cbo_invalidate,
    output logic [XLEN-1:6] writeback_block,
    idu_rnu_if.slave idu_rnu,
    cmu_bcast_if cmu_bcast,
    csr_bcast_if csr_bcast,
    rapt_recovery_if recovery,
    pmp_update_if pmp_update,
    lsu_l1d_if.master lsu_l1d,
    lsu_l1d_mmu_if.master exu_l1d,
    output logic empty_o,
    output logic sq_empty_o,
    input logic clint_timer_int_i,
    input logic clint_sw_int_i,
    input logic [63:0] mtime_i,
    input logic io_interrupt,
    input logic s_ext_irq_i,
    input logic [XLEN-1:0] hart_id_i,
    input logic dm_haltreq_i,
    rapt_debug_if.backend debug,
    output logic halted_o,
    output logic [`RAPT_PC_BITS_OF(XLEN)-1:0] halt_pc_o,
    output logic commit_fire_o,
    output logic [XLEN-1:0] dbg_gpr_rdata_o,
    input logic dbg_gpr_we_i,
    input logic [4:0] dbg_gpr_addr_i,
    input logic [XLEN-1:0] dbg_gpr_wdata_i,
    input logic [63:0] snapshot_ghr,
    input logic [7:0] snapshot_phr,
    input logic [15:0] snapshot_ras_ckpt,
    output logic history_restore,
    output logic [63:0] restore_ghr,
    output logic [7:0] restore_phr,
    output logic [15:0] restore_ras_ckpt,
`ifdef RAPT_H_EXTENSION
    input logic [XLEN-1:2] ifetch_gpf_gpa_i,
    input logic ifetch_gpf_ptw_i,
`endif
`ifdef RAPT_RVFI
    // RISC-V Formal Interface (RVFI) outputs -- NRET=CommitWidth channels
    output [rapt_pkg::CommitWidth-1:0] rvfi_valid,
    output [rapt_pkg::CommitWidth*64-1:0] rvfi_order,
    output [rapt_pkg::CommitWidth*32-1:0] rvfi_insn,
    output [rapt_pkg::CommitWidth-1:0] rvfi_trap,
    output [rapt_pkg::CommitWidth-1:0] rvfi_halt,
    output [rapt_pkg::CommitWidth-1:0] rvfi_intr,
    output [rapt_pkg::CommitWidth*2-1:0] rvfi_mode,
    output [rapt_pkg::CommitWidth*2-1:0] rvfi_ixl,
    output [rapt_pkg::CommitWidth*5-1:0] rvfi_rs1_addr,
    output [rapt_pkg::CommitWidth*5-1:0] rvfi_rs2_addr,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_rs1_rdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_rs2_rdata,
    output [rapt_pkg::CommitWidth*5-1:0] rvfi_rd_addr,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_rd_wdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_pc_rdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_pc_wdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_mem_addr,
    output [rapt_pkg::CommitWidth*(XLEN/8)-1:0] rvfi_mem_rmask,
    output [rapt_pkg::CommitWidth*(XLEN/8)-1:0] rvfi_mem_wmask,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_mem_rdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_mem_wdata,
`endif

    input logic reset
);
  // Optional PMU outputs from submodules are not consumed at core level.
  logic pmu_rob_full_unused;
  logic pmu_sq_full_unused;
  logic pmu_ooo_valid_unused;
  logic pmu_ooo_valid_found_unused;
  logic pmu_ooo_full_unused;
  // RNU stage
  rnu_rou_if rnu_operand ();
  logic rou_rename_empty;
  rnu_rou_if rnu_rou ();  // Re-naming => Issue
  checkpoint_release_if checkpoint_release ();  // accepted correct resolutions

  // ROU stage
  localparam bit DirectDispatch = (rapt_pkg::RenameWidth == rapt_pkg::DispatchWidth);
  localparam int unsigned SteerCandidates = DirectDispatch
      ? rapt_pkg::DispatchWidth : (rapt_pkg::SteerScanEntries - rapt_pkg::DispatchWidth);
  rapt_pkg::execution_domain_t dispatch_candidate_domain[SteerCandidates];
  logic dispatch_candidate_valid[SteerCandidates];
  logic dispatch_candidate_ready[SteerCandidates];
  logic [rapt_pkg::index_bits(SteerCandidates)-1:0]
      dispatch_selected_candidate[rapt_pkg::DispatchWidth];
  rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
  logic dispatch_valid[rapt_pkg::DispatchWidth];
  rou_lsu_if rou_lsu ();  // Commit
  rou_cmu_if rou_cmu ();  // Commit

  rou_csr_if rou_csr ();

  dpu_iq_if disp_alq ();
  rapt_pkg::dispatch_grant_t alu_grant;
  rapt_pkg::dispatch_grant_t dispatch_grant[rapt_pkg::ExecutionDomains];
  dpu_iq_if #(.RS_SIZE(rapt_pkg::BranchQueueEntries)) disp_brq ();
  dpu_iq_if #(.RS_SIZE(rapt_pkg::MulDivQueueEntries)) disp_mdq ();
  dpu_iq_if #(.RS_SIZE(rapt_pkg::CoreConfig.iq_entries)) disp_fpq ();
  dpu_ioq_if disp_ioq ();

  // Integer, branch, memory, MUL/DIV and floating-point producers share the
  // same ownership guard, operand wake and registered ROB completion contract.
  // FP has an independent endpoint so a divide cannot stop an integer port.
  localparam int IntegerIssuePorts = rapt_pkg::CoreConfig.integer_issue_ports;
  // Candidates and accepted packets use the same completion-port layout.
  localparam int BranchPort = rapt_pkg::completion_branch_port(rapt_pkg::CoreConfig);
  localparam int MemoryPort = rapt_pkg::completion_memory_port(rapt_pkg::CoreConfig);
  localparam int MulPort = rapt_pkg::completion_mul_port(rapt_pkg::CoreConfig);
  localparam int FpuPort = rapt_pkg::completion_fpu_port(rapt_pkg::CoreConfig);
  localparam int IntegerSystemPort = rapt_pkg::CoreConfig.integer_system_port;
  rapt_pkg::completion_t wb_integer_raw[IntegerIssuePorts];
  logic completion_guard_accepted[rapt_pkg::CompletionPorts];
`ifdef RAPT_BACKEND_VM_BRIDGE
  localparam int BridgeRobBits = rapt_pkg::ROBIndexBits;
  localparam int BridgeGenerationBits = rapt_pkg::CoreConfig.rob_generation_bits;
  localparam int BridgeTagBits = BridgeRobBits + BridgeGenerationBits;
  rapt_pkg::completion_t wb_integer_ieu[IntegerIssuePorts];
  logic rou_writeback_drain;
  logic bridge_head_valid;
  lsu_l1d_if #(.XLEN(XLEN)) scalar_l1d ();
  lsu_l1d_mmu_if #(.XLEN(XLEN)) scalar_mmu ();
  assign bridge_head_valid = completion_owner.live[rou_cmu.rob_head]
      && completion_owner.executing[rou_cmu.rob_head];

  /* verilator lint_off UNUSEDPARAM */
  localparam logic [2:0] VM_STORE = 3'd6;
  /* verilator lint_on UNUSEDPARAM */
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0] vm_state;
  logic [XLEN-1:2] vm_gpaddr_q;
  logic vm_gptw_q;
  logic hmem_issue_ready;
  /* verilator lint_on UNUSEDSIGNAL */
  logic vm_active, vm_posted, vm_bridge_idle, hmem_drain_request, hmem_response_valid;
  rapt_pkg::completion_t hmem_completion;
`ifdef RAPT_H_EXTENSION
  rapt_pkg::issue_packet_t hmem_issue;
`else
  wire rapt_pkg::issue_packet_t hmem_issue = '0;
`endif

`ifdef RAPT_V_EXTENSION
  // The ROB head owns irreversible VRF and vector-memory effects.
  localparam int VectorRobBits = BridgeRobBits;
  localparam int VectorGenerationBits = BridgeGenerationBits;
  localparam int VectorTagBits = BridgeTagBits;
  typedef struct packed {
    rapt_pkg::pc_t pc;
    rapt_pkg::phys_reg_t prd;
    rapt_pkg::arch_reg_t rd;
  } vector_metadata_t;
  rapt_pkg::issue_packet_t vector_issue;
  rapt_pkg::completion_t vector_completion;
  vector_metadata_t vector_command_metadata, vector_response_metadata;
  logic vector_iq_ready, vector_response_valid, vector_kill_blocked;
  /* verilator lint_off UNUSEDSIGNAL */
  logic vector_command_ready;
  logic vector_authorize_ready, vector_authorized, vector_cancelled;
  logic vector_busy, vector_response_dropped;
  logic [2:0] vector_viq_count;
  /* verilator lint_on UNUSEDSIGNAL */
  logic vector_post_commit_busy, vector_auth_head_valid, vector_auth_is_memory;
  logic vector_fixed_pending  /* verilator public_flat_rd */;
  logic vector_irq_wait;
  logic [VectorTagBits-1:0] vector_auth_head_tag;
  logic [4:0] vector_auth_frs1;
  logic [31:0] vector_vreg_wr_busy;
  logic vector_trap, vector_dirty, vector_fp_dirty, vector_fp_write, vector_mem_valid;
  logic [4:0] vector_rd, vector_fflags, vector_frs1;
  logic [XLEN-1:0] vector_cause, vector_tval, vector_result;
  logic [63:0] vector_fp_result, vector_fp_scalar;
  logic [VectorTagBits-1:0] vector_response_tag;
  logic vector_head_valid, vector_head_safe;

  localparam int VectorIndexBits = $clog2(rapt_pkg::VectorLength) + 1;
  logic vector_mem_ready, vector_mem_write, vector_mem_probe, vector_mem_pair_more;
  logic [XLEN-1:0] vector_mem_addr;
  localparam int VectorMemBits = `RAPT_VLSU_MEM_BITS;
  logic [$clog2(VectorMemBits/16)-1:0] vector_mem_size;
  logic [VectorMemBits-1:0] vector_mem_wdata, vector_mem_rdata;
  logic [VectorTagBits-1:0] vector_mem_tag, vector_mem_rsp_tag;
  logic [VectorIndexBits-1:0] vector_mem_index, vector_mem_rsp_index;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [VectorIndexBits-1:0] vm_index;
  assign vm_index = vector_mem_index;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0] vector_mem_field, vector_mem_rsp_field;
  logic vector_mem_rsp_valid, vector_mem_rsp_ready, vector_mem_rsp_probe;
  logic vector_mem_retry, vector_mem_fault, vector_mem_nonidempotent, vector_mem_response_dropped;
  logic [XLEN-1:0] vector_mem_cause, vector_mem_tval;
  logic vector_drain_request;

  logic vset_issue, retire_vset;
  rapt_pkg::vector_config_t retire_cfg, arch_cfg;
  wire [8:0] vset_type = vector_issue.uop.imm[rapt_pkg::VectorVlBits+:9];
  // Rename has already produced the constant rd and CSR values. Send one
  // constant per dispatch group straight to the normal scalar result bus.
  // Further constants and register AVL operations can use the ordinary ALQ.
  typedef struct packed {
    vector_metadata_t meta;
    rapt_pkg::rob_index_t owner;
    rapt_pkg::rob_generation_t generation;
    rapt_pkg::vector_config_t cfg;
  } vset_result_t;
  vset_result_t direct_cfg, direct_next;
  logic direct_valid, direct_enqueue, direct_writeback;
  wire direct_killed = cmu_bcast.flush_pipe || (direct_valid && recovery.fast_rewind &&
  `RAPT_ROB_YOUNGER(direct_cfg.owner, recovery.owner, recovery.head)
  );

  always_comb begin
    alu_grant = dispatch_grant[rapt_pkg::DOMAIN_INTEGER];
    direct_enqueue = 1'b0;
    direct_next = '0;
    for (int lane = 0; lane < rapt_pkg::DispatchWidth; lane++) begin
      if (!direct_valid && !direct_enqueue && alu_grant.accept[lane]
          && dispatch[lane].uop.execute.vset
          && !dispatch[lane].uop.imm[$bits(
              rapt_pkg::vector_config_t
          )]) begin
        direct_enqueue = 1'b1;
        alu_grant.accept[lane] = 1'b0;
        direct_next.meta = {dispatch[lane].uop.pc, dispatch[lane].prd, dispatch[lane].uop.rd};
        direct_next.owner = dispatch[lane].dest;
        direct_next.generation = dispatch[lane].generation;
        direct_next.cfg = rapt_pkg::vector_config_t'(dispatch[lane].uop.imm);
      end
    end
  end
  always_ff @(posedge clock) begin
    if (reset || direct_killed || direct_writeback) direct_valid <= 1'b0;
    else if (direct_enqueue) direct_valid <= 1'b1;
    if (direct_enqueue) direct_cfg <= direct_next;
  end
  rapt_pkg::completion_t direct_completion;
  always_comb begin
    direct_completion = '0;
    // Recovery releases the buffered slot on the clock edge. The normal
    // completion firewall and ROB rollback handle a simultaneous result.
    direct_completion.valid = direct_valid;
    direct_completion.pc = direct_cfg.meta.pc;
    direct_completion.npc = direct_cfg.meta.pc + rapt_pkg::pc_t'(4);
    direct_completion.rd = direct_cfg.meta.rd;
    direct_completion.prd = direct_cfg.meta.prd;
    direct_completion.dest = direct_cfg.owner;
    direct_completion.generation = direct_cfg.generation;
    direct_completion.result = XLEN'(direct_cfg.cfg.vl);
    direct_completion.updates.control_flow = 1'b1;
  end


  // One system-port write, addressed by the ROB owner. A reused address
  // cannot retire as a vset until its own scalar completion has arrived.
  // Only the youngest retiring configuration changes the CSR bank.
  rapt_pkg::vector_config_t cfg_result[rapt_pkg::CoreConfig.rob_entries];
  wire rapt_pkg::rob_index_t cfg_write_owner = direct_writeback ? direct_cfg.owner : vector_issue.dest;
  always_ff @(posedge clock)
    if (vset_issue || direct_writeback)
      cfg_result[cfg_write_owner] <= direct_writeback ? direct_cfg.cfg : {vset_type,
          wb_integer_ieu[IntegerSystemPort].result[rapt_pkg::VectorVlBits-1:0]};
  // Select the youngest commit address before reading so the distributed
  // RAM has one read port even when several vsets retire in one group.
  rapt_pkg::rob_index_t cfg_read_owner;
  always_comb begin
    retire_vset = 1'b0;
    cfg_read_owner = rou_cmu.rob_head;
    for (int lane = 0; lane < rapt_pkg::CommitWidth; lane++) begin
      if (rou_cmu.slot[lane].valid && !rou_cmu.slot[lane].trap && rou_cmu.slot[lane].vset) begin
        retire_vset = 1'b1;
        cfg_read_owner = VectorRobBits'((int'(rou_cmu.rob_head) + lane) % rapt_pkg::CoreConfig.rob_entries);
      end
    end
  end
  assign retire_cfg = cfg_result[cfg_read_owner];
  wire accept_vector_result = !wb_integer_ieu[IntegerSystemPort].valid;
  wire vector_result_ready = accept_vector_result && vm_bridge_idle;
  wire vector_wb = vector_response_valid && vector_result_ready
      && completion_guard_accepted[IntegerSystemPort];
  // Track VS/FS dirty per ROB slot so back-to-back or multi-wide vector
  // retirements never clobber an incoming vector_wb pulse.
  logic [rapt_pkg::CoreConfig.rob_entries-1:0] rob_vec_dirty, rob_vec_fp_dirty;
  logic retire_vector_dirty, retire_vector_fp_dirty;
  int unsigned rob_commit_count;
  always_comb begin
    retire_vector_dirty = 1'b0;
    retire_vector_fp_dirty = 1'b0;
    rob_commit_count = 0;
    for (int lane = 0; lane < rapt_pkg::CommitWidth; lane++) begin
      automatic
      rapt_pkg::rob_index_t
      idx = VectorRobBits'((int'(rou_cmu.rob_head) + lane) % rapt_pkg::CoreConfig.rob_entries);
      if (rou_cmu.slot[lane].valid) begin
        rob_commit_count = lane + 1;
        retire_vector_dirty |= rob_vec_dirty[idx];
        retire_vector_fp_dirty |= rob_vec_fp_dirty[idx];
      end
    end
  end
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) begin
      rob_vec_dirty <= '0;
      rob_vec_fp_dirty <= '0;
    end else begin
      for (int lane = 0; lane < rapt_pkg::CommitWidth; lane++) begin
        automatic
        rapt_pkg::rob_index_t
        idx = VectorRobBits'((int'(rou_cmu.rob_head) + lane) % rapt_pkg::CoreConfig.rob_entries);
        if (rou_cmu.slot[lane].valid) begin
          rob_vec_dirty[idx] <= 1'b0;
          rob_vec_fp_dirty[idx] <= 1'b0;
        end
      end
      if (vector_wb) begin
        rob_vec_dirty[vector_response_tag[VectorRobBits-1:0]] <= vector_dirty;
        rob_vec_fp_dirty[vector_response_tag[VectorRobBits-1:0]] <= vector_fp_dirty && !vector_trap;
      end
    end
  end
  // Cancel the speculative suffix on the same registered redirect that
  // cancels its ALQ producers. Waiting for checkpoint restoration would put
  // live branch resolution on the VIQ grant and FP preview cancel paths.
  wire vector_issue_rewound = recovery.redirect_valid
      && `RAPT_ROB_YOUNGER(vector_issue.dest, recovery.owner, recovery.head);
  wire vector_cmd_valid = vector_issue.valid && !vector_issue_rewound;
  // Only capacity participates in ALQ selection. Reset and flush already
  // suppress issue.valid and the actual VIQ transfer on the same edge.
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_CAPACITY, !reset && !cmu_bcast.flush_pipe,
                  vector_iq_ready == vector_command_ready)
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_ISSUE_READY, vector_cmd_valid, vector_command_ready)
  // Vector memory reaches the irrevocable owner only after older scalar stores
  // and cache/bus activity have drained. With targeted coherence and a
  // registered memory-idle view, check quiescence directly without an extra
  // global writeback-drain handshake.
  localparam bit FastVectorMemIdle =
      RegisteredDrainCompletion && (1'(`RAPT_L1D_TARGETED_COHERENCE) != 0);
  wire vector_mem_quiescent = FastVectorMemIdle
      ? (rou_lsu.sq_empty && data_idle_i)
      : (rou_lsu.sq_empty && writeback_done);
  // Authorize strictly at architectural ROB head so no vector instruction can
  // mutate VRF or CSRs ahead of an older retiring instruction.
  wire rapt_pkg::rob_index_t vector_auth_slot = rou_cmu.rob_head;
  wire [VectorTagBits-1:0] vector_auth_tag = {
      completion_owner.generation[vector_auth_slot], vector_auth_slot
  };
  assign vector_head_valid = completion_owner.live[vector_auth_slot]
      && completion_owner.executing[vector_auth_slot];
  assign vector_drain_request = vector_auth_head_valid && vector_auth_is_memory
      && vector_head_valid && (vector_auth_head_tag == vector_auth_tag)
      && !cmu_bcast.flush_pipe;
  assign vector_head_safe = !cmu_bcast.flush_pipe && !vector_irq_wait
      && (!vector_auth_is_memory || (vector_drain_request && vector_mem_quiescent));
  assign vector_frs1 = vector_auth_frs1;
  assign vector_command_metadata = {vector_issue.uop.pc, vector_issue.prd, vector_issue.uop.rd};
`ifdef RAPT_SVA_ACTIVE
  wire vector_head_matches_owner = vector_auth_head_tag == vector_auth_tag;
`endif
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_AUTHORIZE_AT_HEAD, vector_authorize_ready,
                  vector_head_matches_owner)
  always_comb begin
    vector_completion = '0;
    vector_completion.valid = vector_response_valid;
    vector_completion.dest = vector_response_tag[VectorRobBits-1:0];
    vector_completion.generation = vector_response_tag[VectorTagBits-1:VectorRobBits];
    vector_completion.pc = vector_response_metadata.pc;
    vector_completion.npc = vector_response_metadata.pc + rapt_pkg::pc_t'(4);
    vector_completion.prd = vector_response_metadata.prd;
    vector_completion.rd = vector_response_metadata.rd;
    vector_completion.result = vector_result;
`ifdef RAPT_H_EXTENSION
    if (vector_trap) vector_completion.result = {1'b0, vm_gptw_q, vm_gpaddr_q};
`endif
    vector_completion.fp_flags_valid = vector_fp_dirty && !vector_trap;
    vector_completion.fp_flags = vector_fflags;
    vector_completion.fp_wen = vector_fp_write && !vector_trap;
    vector_completion.fp_result = vector_fp_result;
    vector_completion.trap = vector_trap;
    vector_completion.cause = 6'(vector_cause);
    vector_completion.tval = vector_tval;
    vector_completion.updates.control_flow = 1'b1;
    vector_completion.updates.system_state = 1'b1;
    vector_completion.updates.exception = 1'b1;
  end
  rapt_vpu_core #(
      .RobBits(VectorRobBits),
      .GenerationBits(VectorGenerationBits),
      .MetadataBits($bits(vector_metadata_t)),
      .ScalarFpAtHead(1'b1),
      .FastHandshake(1'b0),
      .FastResponse(1'b1),
      .ViqEntries(rapt_pkg::VectorViqEntries),
      .Chaining(rapt_pkg::VectorChaining),
      .RowGather(rapt_pkg::VectorRowGather),
      .SegTranspose(rapt_pkg::VectorSegTranspose),
      .XLEN(XLEN),
      .VLEN(rapt_pkg::VectorLength),
      .ELEN(rapt_pkg::VectorElen),
      .BankBits(rapt_pkg::VectorBankBits),
      .Banks(rapt_pkg::VectorBanks),
      .Zvbb(rapt_pkg::VectorBitManip),
      .Zvfhmin(rapt_pkg::VectorHalfConvert),
      .Zvkt(rapt_pkg::VectorDataIndependent),
      .MisalignedMemory(rapt_pkg::VectorMisaligned)
  ) vpu (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .head_safe(vector_head_safe),
      .cmd_metadata(vector_command_metadata),
      .rsp_metadata(vector_response_metadata),
      .authorized(vector_authorized),
      .response_dropped(vector_response_dropped),
      .vector_enabled(csr_bcast.vs != 2'b00),
      .retire_cfg_valid(retire_vset),
      .retire_cfg,
      .arch_cfg,
      .cmd_valid(vector_cmd_valid),
      .cmd_ready(vector_command_ready),
      .cmd_space(vector_iq_ready),
      .cmd_tag({vector_issue.generation, vector_issue.dest}),
      .cmd_insn(vector_issue.uop.imm),
      .cmd_rs1(vector_issue.op1),
      .cmd_rs2(vector_issue.op2),
      .cmd_frs1(vector_fp_scalar),
      .cmd_frm(csr_bcast.frm),
      .cmd_fp_enabled(rapt_pkg::FpuEnable && csr_bcast.fs != 2'b00),
      .authorize_valid(vector_head_valid),
      .authorize_ready(vector_authorize_ready),
      .authorize_tag(vector_auth_tag),
      .kill_valid(1'b0),
      .kill_tag('0),
      .flush_spec_valid(cmu_bcast.flush_pipe),
      .rewind_valid(recovery.redirect_valid),
      .rewind_owner(recovery.owner),
      .rewind_head(recovery.head),
      .auth_head_valid(vector_auth_head_valid),
      .auth_head_tag(vector_auth_head_tag),
      .auth_is_memory(vector_auth_is_memory),
      .auth_frs1(vector_auth_frs1),
      .cancelled(vector_cancelled),
      .kill_blocked(vector_kill_blocked),
      .busy(vector_busy),
      .post_commit_busy(vector_post_commit_busy),
      .fixed_pending(vector_fixed_pending),
      .vreg_wr_busy(vector_vreg_wr_busy),
      .viq_count(vector_viq_count),
      .rsp_valid(vector_response_valid),
      .rsp_ready(vector_result_ready && completion_guard_accepted[IntegerSystemPort]),
      .rsp_tag(vector_response_tag),
      .rsp_trap(vector_trap),
      .rsp_cause(vector_cause),
      .rsp_tval(vector_tval),
      .rsp_rd(vector_rd),
      .rsp_result(vector_result),
      .rsp_dirty(vector_dirty),
      .rsp_fflags(vector_fflags),
      .rsp_fp_dirty(vector_fp_dirty),
      .rsp_fp_write(vector_fp_write),
      .rsp_fp_result(vector_fp_result),
      .mem_valid(vector_mem_valid),
      .mem_ready(vector_mem_ready),
      .mem_write(vector_mem_write),
      .mem_probe(vector_mem_probe),
      .mem_pair_more(vector_mem_pair_more),
      .mem_addr(vector_mem_addr),
      .mem_size(vector_mem_size),
      .mem_wdata(vector_mem_wdata),
      .mem_tag(vector_mem_tag),
      .mem_index(vector_mem_index),
      .mem_field(vector_mem_field),
      .mem_rsp_valid(vector_mem_rsp_valid),
      .mem_rsp_ready(vector_mem_rsp_ready),
      .mem_rsp_tag(vector_mem_rsp_tag),
      .mem_rsp_index(vector_mem_rsp_index),
      .mem_rsp_field(vector_mem_rsp_field),
      .mem_rsp_probe(vector_mem_rsp_probe),
      .mem_rdata(vector_mem_rdata),
      .mem_retry(vector_mem_retry),
      .mem_fault(vector_mem_fault),
      .mem_non_idempotent(vector_mem_nonidempotent),
      .mem_cause(vector_mem_cause),
      .mem_tval(vector_mem_tval),
      .mem_response_dropped(vector_mem_response_dropped),
      .host_valid(1'b0),
      .host_ready(),
      .host_write(1'b0),
      .host_addr('0),
      .host_size('0),
      .host_wdata('0),
      .host_rsp_valid(),
      .host_rsp_ready(1'b0),
      .host_rdata()
  );

`ifndef SYNTHESIS
`ifndef RAPT_USE_SRAM_MACRO
`ifdef USE_DPI_C
  // Observe functional VRF SRAMs, rather than reconstructing their contents
  // from completed instructions. These views add no synthesis hardware.
  logic [7:0] vector_byte_view[32*rapt_pkg::VectorLength/8] /* verilator public_flat_rd */;
  logic [XLEN-1:0] vector_csr_view[7] /* verilator public_flat_rd */;
  logic [31:0] vector_wr_busy_view /* verilator public_flat_rd */;
  assign vector_wr_busy_view = vector_vreg_wr_busy;
  for (
      genvar byte_index = 0; byte_index < 32 * rapt_pkg::VectorLength / 8; byte_index++
  ) begin : g_vector_observe
    localparam int WordIndex = byte_index / (rapt_pkg::VectorBankBits / 8);
    localparam int BankIndex = WordIndex % rapt_pkg::VectorBanks;
    localparam int RowIndex  = WordIndex / rapt_pkg::VectorBanks;
    localparam int BitOffset = (byte_index % (rapt_pkg::VectorBankBits / 8)) * 8;
    assign vector_byte_view[byte_index] =
        vpu.u_vpu.u_vrf.g_bank[BankIndex].u_sram.mem[RowIndex][BitOffset+:8];
  end
  assign vector_csr_view[0] = XLEN'(vpu.u_vpu.vstart);
  assign vector_csr_view[1] = XLEN'(vpu.u_vpu.vxsat);
  assign vector_csr_view[2] = XLEN'(vpu.u_vpu.vxrm);
  assign vector_csr_view[3] = XLEN'({vpu.u_vpu.vxrm, vpu.u_vpu.vxsat});
  assign vector_csr_view[4] = vpu.u_vpu.vl;
  assign vector_csr_view[5] = vpu.u_vpu.vtype;
  assign vector_csr_view[6] = XLEN'(rapt_pkg::VectorLength/8);
`endif
`endif
`endif
`else
  localparam bit FastVectorMemIdle = 1'b0;
  localparam int VectorTagBits = BridgeTagBits;
  localparam int VectorIndexBits = $clog2(rapt_pkg::VectorLength) + 1;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_data_idle = data_idle_i;
  logic vector_mem_ready, vector_mem_rsp_valid, vector_mem_rsp_probe;
  logic [VectorTagBits-1:0] vector_mem_rsp_tag;
  logic [VectorIndexBits-1:0] vector_mem_rsp_index;
  logic [2:0] vector_mem_rsp_field;
  logic [63:0] vector_mem_rdata;
  logic vector_mem_retry, vector_mem_fault, vector_mem_nonidempotent;
  logic [XLEN-1:0] vector_mem_cause, vector_mem_tval;
  /* verilator lint_on UNUSEDSIGNAL */
  wire vector_drain_request = 1'b0, vector_response_valid = 1'b0, direct_writeback = 1'b0;
  wire vector_post_commit_busy = 1'b0, vector_irq_wait = 1'b0;
  wire accept_vector_result = 1'b0, vector_result_ready = 1'b0;
  wire rapt_pkg::completion_t direct_completion = '0, vector_completion = '0;
  wire vector_mem_valid = 1'b0, vector_mem_write = 1'b0, vector_mem_probe = 1'b0;
  wire [XLEN-1:0] vector_mem_addr = '0;
  wire [1:0] vector_mem_size = '0;
  wire [63:0] vector_mem_wdata = '0;
  wire [VectorTagBits-1:0] vector_mem_tag = '0;
  wire [VectorIndexBits-1:0] vector_mem_index = '0;
  wire vector_mem_pair_more = 1'b0;
  wire [2:0] vector_mem_field = '0;
  wire vector_mem_rsp_ready = 1'b1;
`endif

`ifdef RAPT_V_EXTENSION
  assign direct_writeback = direct_completion.valid && accept_vector_result
      && !vector_response_valid && !hmem_response_valid;
`endif
  assign writeback_drain = rou_writeback_drain
      || (!FastVectorMemIdle && vector_drain_request) || hmem_drain_request;
  for (genvar p = 0; p < IntegerIssuePorts; p++) begin : g_vector_completion_mux
    if (p == IntegerSystemPort) begin : g_system
      assign wb_integer_raw[p] = (vector_response_valid && vector_result_ready) ? vector_completion
          : hmem_response_valid ? hmem_completion : direct_writeback ? direct_completion : wb_integer_ieu[p];
    end else begin : g_other
      assign wb_integer_raw[p] = wb_integer_ieu[p];
    end
  end

  localparam bit FullSystemCompletion = 1'b1;
  rapt_backend_vm_bridge #(
      .XLEN(XLEN),
      .BridgeRobBits(BridgeRobBits),
      .BridgeGenerationBits(BridgeGenerationBits),
      .VectorTagBits(VectorTagBits),
      .VectorIndexBits(VectorIndexBits)
  ) u_vm_bridge (
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .pmp_update(pmp_update),
      .lsu_l1d(lsu_l1d),
      .scalar_l1d(scalar_l1d),
      .exu_l1d(exu_l1d),
      .scalar_mmu(scalar_mmu),
      .vector_mem_valid(vector_mem_valid),
      .vector_mem_write(vector_mem_write),
      .vector_mem_probe(vector_mem_probe),
      .vector_mem_pair_more(vector_mem_pair_more),
      .vector_mem_addr(vector_mem_addr),
      .vector_mem_size(vector_mem_size),
      .vector_mem_wdata(vector_mem_wdata),
      .vector_mem_tag(vector_mem_tag),
      .vector_mem_index(vector_mem_index),
      .vector_mem_field(vector_mem_field),
      .vector_mem_rsp_ready(vector_mem_rsp_ready),
      .vector_response_valid(vector_response_valid),
      .hmem_issue(hmem_issue),
      .bridge_head_valid(bridge_head_valid),
      .vector_irq_wait(vector_irq_wait),
      .head_tag({completion_owner.generation[rou_cmu.rob_head], rou_cmu.rob_head}),
      .sq_empty(rou_lsu.sq_empty),
      .writeback_done(writeback_done),
      .hmem_completion_accepted(completion_guard_accepted[IntegerSystemPort]),
      .hmem_issue_ready(hmem_issue_ready),
      .hmem_drain_request(hmem_drain_request),
      .hmem_response_valid(hmem_response_valid),
      .hmem_completion(hmem_completion),
      .vm_active_o(vm_active),
      .vm_posted_o(vm_posted),
      .vm_bridge_idle_o(vm_bridge_idle),
      .vm_state_o(vm_state),
      .vm_gpaddr_o(vm_gpaddr_q),
      .vm_gptw_o(vm_gptw_q),
      .vector_mem_ready(vector_mem_ready),
      .vector_mem_rsp_valid(vector_mem_rsp_valid),
      .vector_mem_rsp_tag(vector_mem_rsp_tag),
      .vector_mem_rsp_index(vector_mem_rsp_index),
      .vector_mem_rsp_field(vector_mem_rsp_field),
      .vector_mem_rsp_probe(vector_mem_rsp_probe),
      .vector_mem_rdata(vector_mem_rdata),
      .vector_mem_retry(vector_mem_retry),
      .vector_mem_fault(vector_mem_fault),
      .vector_mem_nonidempotent(vector_mem_nonidempotent),
      .vector_mem_cause(vector_mem_cause),
      .vector_mem_tval(vector_mem_tval)
  );
`ifdef RAPT_V_EXTENSION
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_MEMORY_RESPONSE_MATCH, vector_mem_rsp_valid,
                  !vector_mem_response_dropped)

  `RAPT_SVA_IMPLY(clock, reset, VECTOR_SCALAR_DEST,
                  vector_response_valid && !vector_trap && !vector_fp_write,
                  vector_rd == vector_response_metadata.rd)
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_NO_AUTHORIZED_KILL, 1'b1, !vector_kill_blocked)
`endif
`else
  localparam bit FullSystemCompletion = 1'b0;
  wire vector_post_commit_busy = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_data_idle = data_idle_i;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  rapt_pkg::completion_t wb_fpu;
  rapt_pkg::completion_t wb_branch;
  rapt_pkg::completion_t exu_ioq_bcast;
  rapt_pkg::completion_t exu_wb_mul;
  rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t completion_accepted[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t operand_wake[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t branch_wake[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t memory_wake;
  rapt_pkg::completion_t local_integer_wake[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t local_fp_wake[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t feu_local_wake[rapt_pkg::CompletionPorts];
  if (!rapt_pkg::PmaRegionsValid) begin : g_invalid_pma_regions
    $error("Invalid PMA regions: bounds, alignment, overlap or mapped attributes");
  end
  rob_completion_owner_if completion_owner ();

  rapt_backend_completion #(
      .LocalIntegerWake(LocalIntegerWake),
      .LocalMemoryWake(LocalMemoryWake),
      .LocalFpWake(LocalFpWake),
      .RegisteredOperandWakePorts(RegisteredOperandWakePorts),
      .FullSystemCompletion(FullSystemCompletion)
  ) u_completion (
      .clock(clock),
      .reset(reset),
      .flush_pipe(cmu_bcast.flush_pipe),
      .recovery_fast_rewind(recovery.fast_rewind),
      .recovery_owner(recovery.owner),
      .recovery_head(recovery.head),
      .completion_owner(completion_owner),
      .wb_integer_raw(wb_integer_raw),
      .wb_fpu(wb_fpu),
      .wb_branch(wb_branch),
      .exu_ioq_bcast(exu_ioq_bcast),
      .exu_wb_mul(exu_wb_mul),
      .completion_guard_accepted(completion_guard_accepted),
      .completion_accepted(completion_accepted),
      .completion(completion),
      .operand_wake(operand_wake),
      .branch_wake(branch_wake),
      .memory_wake(memory_wake),
      .local_integer_wake(local_integer_wake),
      .local_fp_wake(local_fp_wake),
      .feu_local_wake(feu_local_wake)
  );

  // Operand reads happen on the dispatch lanes, after ROB/spill residency.
  exu_prf_if #(.Width(rapt_pkg::DispatchWidth)) exu_prf ();
  exu_csr_if exu_csr ();

`ifndef SYNTHESIS
`ifdef VERILATOR
  typedef enum logic [1:0] {
    P_EMPTY,
    P_VALID,
    P_STALL,
    P_SQUASH
  } pipe_state_e;
  pipe_state_e pipe_decode_state  [  rapt_pkg::DecodeWidth];
  pipe_state_e pipe_rename_state  [  rapt_pkg::RenameWidth];
  pipe_state_e pipe_dispatch_state[rapt_pkg::DispatchWidth];
  pipe_state_e pipe_commit_state  [  rapt_pkg::CommitWidth];
  logic [rapt_pkg::CompletionPorts-1:0] pipe_cdb_valid_mask, pipe_result_wb_valid_mask;
  logic [$clog2(rapt_pkg::CompletionPorts+1)-1:0] pipe_cdb_valid_count;
  logic pipe_cdb_multi_valid, pipe_result_wb_multi_valid;
  for (genvar s = 0; s < rapt_pkg::DecodeWidth; s++) begin : g_pipe_decode_state
    assign pipe_decode_state[s] = cmu_bcast.flush_pipe ? P_SQUASH : !idu_rnu.valid[s] ? P_EMPTY
        : idu_rnu.ready[s] ? P_VALID : P_STALL;
  end
  for (genvar s = 0; s < rapt_pkg::RenameWidth; s++) begin : g_pipe_rename_state
    assign pipe_rename_state[s] = cmu_bcast.flush_pipe ? P_SQUASH : !rnu_rou.valid[s] ? P_EMPTY
        : rnu_rou.ready[s] ? P_VALID : P_STALL;
  end
  for (genvar s = 0; s < rapt_pkg::DispatchWidth; s++) begin : g_pipe_dispatch_state
    assign pipe_dispatch_state[s] = cmu_bcast.flush_pipe ? P_SQUASH : !dispatch_valid[s] ? P_EMPTY
        : P_VALID;
  end
  for (genvar s = 0; s < rapt_pkg::CommitWidth; s++) begin : g_pipe_commit_state
    assign pipe_commit_state[s] = rou_cmu.slot[s].valid ? P_VALID : P_EMPTY;
  end
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_pipe_cdb_state
    assign pipe_cdb_valid_mask[p] = completion[p].valid;
    assign pipe_result_wb_valid_mask[p] = completion[p].valid && completion[p].rd != 0;
  end
  assign pipe_cdb_valid_count = $clog2(
      rapt_pkg::CompletionPorts + 1
  )'($countones(
      pipe_cdb_valid_mask
  ));
  assign pipe_cdb_multi_valid = $countones(pipe_cdb_valid_mask) > 1;
  assign pipe_result_wb_multi_valid = $countones(pipe_result_wb_valid_mask) > 1;
`endif
`endif

  logic clint_timer_trap;
  logic clint_sw_trap;
  logic clint_ext_trap;
  logic s_int_pending;
  logic [`RAPT_XLEN-1:0] s_int_cause;

  // Per-hart interrupt gating. The cluster CLINT supplies raw
  // timer/software interrupt levels; AND them with the per-hart CSR
  // enables (mie / mstatus) before they reach the trap-decision logic in
  // ROU. The external (PLIC) line is gated identically.
  assign clint_timer_trap = clint_timer_int_i && csr_bcast.timer_int_en;
  assign clint_sw_trap    = clint_sw_int_i && csr_bcast.sw_int_en;
  assign clint_ext_trap   = io_interrupt && csr_bcast.ext_int_en;

  // RNU (Re-naming Unit): pure rename: RNQ + freelist + maptable
  logic [`RAPT_PHY_LEN-1:0] rnu_map_snapshot[`RAPT_REG_SIZE];
  logic [`RAPT_PHY_LEN-1:0] rnu_rat_snapshot[`RAPT_REG_SIZE];
  logic rnu_checkpoint_restored;
  logic [rapt_pkg::CoreConfig.phys_regs-1:0] rnu_prf_reclaim_mask;
  logic lsu_younger_busy;

  rapt_rnu rnu (
`ifdef RAPT_V_EXTENSION
      .committed_vector_config(retire_vset ? retire_cfg : arch_cfg),
`endif
      .clock(clock),

      .rou_cmu  (rou_cmu),
      .cmu_bcast(cmu_bcast),

      .idu_rnu(idu_rnu),
      .rnu_rou(rnu_rou),
      .recovery(recovery),
      .checkpoint_release(checkpoint_release),
      .snapshot_ghr(snapshot_ghr),
      .snapshot_phr(snapshot_phr),
      .snapshot_ras_ckpt(snapshot_ras_ckpt),
      .debug_step_i(debug.step),
      .dbg_gpr_we_i(dbg_gpr_we_i),
      .dbg_gpr_addr_i(dbg_gpr_addr_i),
      .history_restore(history_restore),
      .restore_ghr(restore_ghr),
      .restore_phr(restore_phr),
      .restore_ras_ckpt(restore_ras_ckpt),
      .checkpoint_restored(rnu_checkpoint_restored),
      .prf_reclaim_mask(rnu_prf_reclaim_mask),

      .map_snapshot(rnu_map_snapshot),
      .rat_snapshot(rnu_rat_snapshot),

      .reset(reset)
  );

  // ROU (Re-Order Unit)
  // The ROU owns the merged registered skid and allocation handshake.
  for (genvar s = 0; s < rapt_pkg::RenameWidth; s++) begin : g_rename_allocation
    assign rnu_operand.slot[s] = rnu_rou.slot[s];
    assign rnu_operand.valid[s] = rnu_rou.valid[s];
    assign rnu_operand.checkpoint_valid[s] = rnu_rou.checkpoint_valid[s];
    assign rnu_operand.checkpoint[s] = rnu_rou.checkpoint[s];
    assign rnu_rou.ready[s] = rnu_operand.ready[s];
  end
  assign rnu_operand.empty = rnu_rou.empty;

  logic drain_completion;
  if (RegisteredDrainCompletion) begin : g_registered_drain
    // Sample the vector fence in parallel with the memory drain. Include a
    // grant on this edge so a newly irrevocable owner cannot slip behind an
    // idle sample. Keep the live fixed-point fence at retirement for vxsat.
`ifdef RAPT_V_EXTENSION
    logic vector_drained_q;
    always_ff @(posedge clock) begin
      vector_drained_q <= !reset && !vector_post_commit_busy && !vector_authorize_ready;
    end
    assign drain_completion = writeback_done && vector_drained_q;
    `RAPT_SVA_IMPLY(clock, reset, VECTOR_DRAIN_OWNERSHIP, drain_completion,
                    !vector_post_commit_busy)
`else
    assign drain_completion = writeback_done;
`endif
  end else begin : g_live_drain
    // Standalone clients may provide live cache status. Capture that status and
    // SQ quiescence together, and discard it when its serialized owner leaves.
    always_ff @(posedge clock) begin
      drain_completion <= writeback_drain && writeback_done && rou_lsu.sq_empty
          && !vector_post_commit_busy;
      if (reset || cmu_bcast.flush_pipe) drain_completion <= 1'b0;
    end
  end

  localparam bit TagOnlyBackend = DerivedConstants;
  localparam int IeuReadPorts = TagOnlyBackend ? (2 + 2 * (IntegerIssuePorts + 1)) : 2;
  localparam int BaseIntReadPorts = IeuReadPorts + 1;
  localparam int IOQIntegerReadPorts = (rapt_pkg::DispatchWidth >= 2) ? 2 : 1;
  logic [rapt_pkg::PLENPkg-1:0] ioq_operand_address[IOQIntegerReadPorts];
  logic [XLEN-1:0] ioq_operand_value[IOQIntegerReadPorts];
  logic ioq_operand_valid[IOQIntegerReadPorts];
  logic [rapt_pkg::PLENPkg-1:0] extra_operand_address[BaseIntReadPorts+IOQIntegerReadPorts];
  logic [XLEN-1:0] extra_operand_value[BaseIntReadPorts+IOQIntegerReadPorts];
  logic extra_operand_valid[BaseIntReadPorts+IOQIntegerReadPorts];
  logic [rapt_pkg::PLENPkg-1:0] int_operand_address[BaseIntReadPorts];
  logic [XLEN-1:0] int_operand_value[BaseIntReadPorts];
  logic int_operand_valid[BaseIntReadPorts];
  logic [1:0][rapt_pkg::PLENPkg-1:0] int_source_regs[rapt_pkg::DispatchWidth];
  rapt_pkg::fp_sources_t fp_read_source, fp_dispatch_source[rapt_pkg::DispatchWidth];
  logic [2:0][63:0] fp_queue_read_value;
  logic [2:0] fp_read_ready;
  for (genvar s = 0; s < rapt_pkg::DispatchWidth; s++) begin : g_operand_int_dispatch
    assign int_source_regs[s] = {exu_prf.pr2[s], exu_prf.pr1[s]};
  end
  // Route ROU-owned debug outputs through a narrow interface instance so
  // debug.csr_supported and debug.csr_rdata remain exclusively driven here.
  rapt_debug_if #(.XLEN(XLEN)) rou_debug ();
  assign rou_debug.enable = debug.enable;
  assign rou_debug.step = debug.step;
  assign rou_debug.stepie = debug.stepie;
  assign rou_debug.stopcount = debug.stopcount;
  assign rou_debug.ebreak = debug.ebreak;
  assign rou_debug.resume_valid = debug.resume_valid;
  assign rou_debug.resume_pc = debug.resume_pc;
  assign rou_debug.resume_prv = debug.resume_prv;
  assign rou_debug.resume_virt = debug.resume_virt;
  assign rou_debug.csr_sel = debug.csr_sel;
  assign rou_debug.csr_we = debug.csr_we;
  assign rou_debug.fpr_sel = debug.fpr_sel;
  assign rou_debug.fpr_we = debug.fpr_we;
  assign rou_debug.reg_addr = debug.reg_addr;
  assign rou_debug.reg_wdata = debug.reg_wdata;
  assign debug.resume_ack = rou_debug.resume_ack;
  assign debug.cause = rou_debug.cause;
  assign debug.prv = rou_debug.prv;
  assign debug.virt = rou_debug.virt;
  assign debug.fetch_block = rou_debug.fetch_block;
  assign debug.fpr_rdata = rou_debug.fpr_rdata;

  rapt_rou #(
`ifdef RAPT_V_EXTENSION
      .ShareVectorFpPort(1'b1),
      .FpWritePorts((32'(1) << MemoryPort) | (32'(1) << FpuPort)
                    | (32'(1) << IntegerSystemPort)),
`else
      .FpWritePorts((32'(1) << MemoryPort) | (32'(1) << FpuPort)),
`endif
      .SeparateOperandWake(1'b1),
      .RegisteredDrainCompletion(1'b1),
      .CompactFpOperands(CompactFpOperands),
      .RegisteredDispatchPayload(RegisteredDispatchPayload && !DirectDispatch),
      .DirectRenameInput(rapt_pkg::RenameWidth == rapt_pkg::DispatchWidth),
      .DirectDispatch(DirectDispatch),
      .EarlyBranchRecovery(1'b1),
      .FastBranchRewind(1'b1),
      .DerivedConstants(DerivedConstants),
      .TagOnlyDispatch(TagOnlyBackend),
      .SteerCandidates(SteerCandidates)
  ) rou (
`ifdef RAPT_V_EXTENSION
      .vector_fixed_pending,
      .vector_irq_wait,
      .fp_scalar_rs1_addr(vector_frs1),
      .fp_scalar_rs1_data(vector_fp_scalar),
`endif
      .fp_read_source,
      .fp_dispatch_source,
      .operand_read_value(fp_queue_read_value),
      .fp_read_ready,
      .operand_wake(operand_wake),
      .early_branch(completion_accepted[BranchPort]),
      .checkpoint_restore_hit_i(rnu_checkpoint_restored),
      .lsu_younger_busy_i(lsu_younger_busy),
      .writeback_done(drain_completion),
`ifdef RAPT_BACKEND_VM_BRIDGE
      .writeback_drain(rou_writeback_drain),
`else
      .writeback_drain(writeback_drain),
`endif
      .writeback_clean(writeback_clean),
      .writeback_cbo(writeback_cbo),
      .writeback_cbo_invalidate(writeback_cbo_invalidate),
      .writeback_block(writeback_block),
      .completion(completion),
      .completion_owner(completion_owner),
      .clock(clock),

      .rnu_rou(rnu_operand),
      .rename_buffer_empty_o(rou_rename_empty),
      .recovery(recovery),
      .checkpoint_release(checkpoint_release),

      // issue
      .exu_prf(exu_prf),
      .dispatch(dispatch),
      .candidate_domain(dispatch_candidate_domain),
      .candidate_valid(dispatch_candidate_valid),
      .candidate_ready(dispatch_candidate_ready),
      .selected_valid(dispatch_valid),
      .selected_candidate(dispatch_selected_candidate),

      .csr_bcast(csr_bcast),
      .clint_timer_trap(clint_timer_trap),
      .clint_sw_trap(clint_sw_trap),
      .clint_ext_trap(clint_ext_trap),
      .s_int_pending(s_int_pending),
      .s_int_cause(s_int_cause),

      .rou_cmu(rou_cmu),
      .rou_csr(rou_csr),
      .rou_lsu(rou_lsu),

      .dm_haltreq_i (dm_haltreq_i),
      .debug        (rou_debug),
      .halted_o     (halted_o),
      .halt_pc_o    (halt_pc_o),
      .commit_fire_o(commit_fire_o),

      .pmu_rob_full(pmu_rob_full_unused),
`ifdef RAPT_H_EXTENSION
      .ifetch_gpf_gpa_i(ifetch_gpf_gpa_i),
      .ifetch_gpf_ptw_i(ifetch_gpf_ptw_i),
`endif

      .reset(reset)
  );

  // PRF (Physical Register File): top-level shared resource
  // Debug: architectural register view (committed + speculative)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0] rf    [`RAPT_REG_SIZE]  /* verilator public_flat_rd */;
  logic [XLEN-1:0] rf_map[`RAPT_REG_SIZE];
  /* verilator lint_on UNUSEDSIGNAL */

`ifdef RAPT_RVFI
  logic [XLEN-1:0] rvfi_rd_data[rapt_pkg::CommitWidth];
`endif

  for (genvar r = 0; r < BaseIntReadPorts; r++) begin : g_existing_integer_read
    assign extra_operand_address[r] = int_operand_address[r];
    assign int_operand_value[r] = extra_operand_value[r];
    assign int_operand_valid[r] = extra_operand_valid[r];
  end
  for (genvar r = 0; r < IOQIntegerReadPorts; r++) begin : g_ioq_integer_read
    assign extra_operand_address[BaseIntReadPorts+r] = ioq_operand_address[r];
    assign ioq_operand_value[r] = extra_operand_value[BaseIntReadPorts+r];
    assign ioq_operand_valid[r] = extra_operand_valid[BaseIntReadPorts+r];
  end
  rapt_prf #(
      .ExtraReadPorts(BaseIntReadPorts + IOQIntegerReadPorts),
      .TagOnlyDispatch(TagOnlyBackend)
  ) prf (
      .extra_address(extra_operand_address),
      .extra_value(extra_operand_value),
      .extra_valid(extra_operand_valid),
      .completion(operand_wake),
      .clock(clock),
      .reset(reset),

      .prf_rd(exu_prf),

      .rou_cmu  (rou_cmu),
      .cmu_bcast(cmu_bcast),
      .reclaim_mask(rnu_prf_reclaim_mask),

      .map_snapshot(rnu_map_snapshot),
      .rat_snapshot(rnu_rat_snapshot),

      .rf    (rf),
      .rf_map(rf_map),

      .dbg_we_i   (dbg_gpr_we_i),
      .dbg_addr_i (dbg_gpr_addr_i),
      .dbg_wdata_i(dbg_gpr_wdata_i),
      .dbg_rdata_o(dbg_gpr_rdata_o)

`ifdef RAPT_RVFI,
      .rvfi_rd_data(rvfi_rd_data)
`endif
  );

  rapt_pkg::dispatch_capacity_t dispatch_capacity[rapt_pkg::ExecutionDomains];
  rapt_dpu #(
      .NumCandidates(SteerCandidates),
      .InOrderPrefix(DirectDispatch)
  ) dpu (
      .clock(clock),
      .reset(reset),
      .candidate_domain(dispatch_candidate_domain),
      .candidate_valid(dispatch_candidate_valid),
      .candidate_ready(dispatch_candidate_ready),
      .selected_valid(dispatch_valid),
      .selected_candidate(dispatch_selected_candidate),
      .capacity(dispatch_capacity),
      .grant(dispatch_grant)
  );

`ifndef RAPT_V_EXTENSION
  assign alu_grant = dispatch_grant[rapt_pkg::DOMAIN_INTEGER];
`endif
  rapt_dispatch_iq_adapter dispatch_alq (
      .queue(disp_alq),
      .capacity(dispatch_capacity[rapt_pkg::DOMAIN_INTEGER]),
      .grant(alu_grant)
  );
  rapt_dispatch_iq_adapter dispatch_brq (
      .queue(disp_brq),
      .capacity(dispatch_capacity[rapt_pkg::DOMAIN_BRANCH]),
      .grant(dispatch_grant[rapt_pkg::DOMAIN_BRANCH])
  );
  rapt_dispatch_iq_adapter dispatch_mdq (
      .queue(disp_mdq),
      .capacity(dispatch_capacity[rapt_pkg::DOMAIN_MULDIV]),
      .grant(dispatch_grant[rapt_pkg::DOMAIN_MULDIV])
  );
  rapt_dispatch_iq_adapter dispatch_fpq (
      .queue(disp_fpq),
      .capacity(dispatch_capacity[rapt_pkg::DOMAIN_FLOAT]),
      .grant(dispatch_grant[rapt_pkg::DOMAIN_FLOAT])
  );
  rapt_dispatch_ioq_adapter dispatch_ioq (
      .queue(disp_ioq),
      .capacity(dispatch_capacity[rapt_pkg::DOMAIN_MEMORY]),
      .grant(dispatch_grant[rapt_pkg::DOMAIN_MEMORY])
  );

  rapt_ieu #(
      .LocalIntegerWake(LocalIntegerWake),
      .TagOnly(TagOnlyBackend),
      .PreIssueVector(DirectDispatch || (rapt_pkg::VectorViqEntries > 1))
  ) ieu (
      .early_completion(completion_accepted),
      .int_source_regs,
      .operand_read_address(int_operand_address[0:IeuReadPorts-1]),
      .operand_read_value(int_operand_value[0:IeuReadPorts-1]),
      .operand_read_valid(int_operand_valid[0:IeuReadPorts-1]),
      .local_integer_wake(local_integer_wake),
      .branch_wake(branch_wake),
      .memory_wake(memory_wake),
      .cancel_valid(recovery.redirect_valid),
      .cancel_head(recovery.head),
      .cancel_owner(recovery.owner),
      .completion(operand_wake),
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .dispatch(dispatch),
      .disp_alq(disp_alq),
      .disp_brq(disp_brq),
      .disp_mdq(disp_mdq),

      .integer_system_issue_enable(1'b1),
`ifdef RAPT_ZAWRS
      .reservation_valid(exu_l1d.reservation_valid),
      .wrs_debug_wakeup(dm_haltreq_i || debug.step),
`endif
`ifdef RAPT_V_EXTENSION
      .vector_issue_ready(vector_iq_ready),
      .vector_issue(vector_issue),
      .vset_issue,
`endif
`ifdef RAPT_H_EXTENSION
      .hmem_issue_ready(hmem_issue_ready),
      .hmem_issue(hmem_issue),
`endif
      .exu_csr(exu_csr),
`ifdef RAPT_BACKEND_VM_BRIDGE
      .wb_integer_raw(wb_integer_ieu),
`else
      .wb_integer_raw(wb_integer_raw),
`endif
      .wb_branch(wb_branch),
      .exu_wb_mul(exu_wb_mul),
      .pmu_ooo_valid(pmu_ooo_valid_unused),
      .pmu_ooo_valid_found(pmu_ooo_valid_found_unused),
      .pmu_ooo_full(pmu_ooo_full_unused)
  );

  logic fp_issue_enable_unused;
  if (rapt_pkg::FpuEnable) begin : g_feu
    rapt_feu #(
        .LocalFpWake(LocalFpWake),
        .TagOnly(TagOnlyBackend)
    ) feu (
        .early_completion(completion_accepted),
        .int_source_regs,
        .fp_dispatch_source,
        .fp_read_source,
        .operand_read_value(fp_queue_read_value),
        .fp_read_ready,
        .int_operand_address(int_operand_address[IeuReadPorts]),
        .int_operand_value(int_operand_value[IeuReadPorts]),
        .int_operand_valid(int_operand_valid[IeuReadPorts]),
        .local_fp_wake(feu_local_wake),
        .cancel_valid(recovery.redirect_valid),
        .cancel_head(recovery.head),
        .cancel_owner(recovery.owner),
        .completion(operand_wake),
        .clock(clock),
        .reset(reset),
        .cmu_bcast(cmu_bcast),
        .csr_bcast(csr_bcast),
        .dispatch(dispatch),
        .disp_fpq(disp_fpq),

        .wb_fpu(wb_fpu),
        .wb_accept(completion_guard_accepted[FpuPort]),
        .completion_ready(1'b1),
        .issue_enable(fp_issue_enable_unused)
    );
  end else begin : g_no_feu
    // FP uops trap at decode and retire through the integer system pipe, so
    // the FP queue, its operand reads and the FPU completion port stay idle.
    assign fp_read_source = '0;
    assign int_operand_address[IeuReadPorts] = '0;
    assign wb_fpu = '0;
    assign fp_issue_enable_unused = 1'b0;
    assign disp_fpq.free_found = '{default: 1'b0};
    assign disp_fpq.free_idx = '{default: '0};
  end

  // CMU (ComMit Unit)
  rapt_cmu cmu (
      .clock(clock),

      .rou_cmu  (rou_cmu),
      .cmu_bcast(cmu_bcast),

      .reset(reset)
  );

  // The cluster shares one CSR map. The DM decodes the address once for all harts.
  assign debug.csr_supported = 1'b1;
  assign debug.csr_rdata = exu_csr.rdata;
  rapt_csr csrs (
      .clock  (clock),
      .mtime_i(mtime_i),

      .hart_id_i(hart_id_i),

      .rou_csr(rou_csr),
      .exu_csr(exu_csr),

      .csr_bcast (csr_bcast),
      .pmp_update(pmp_update),

      .s_int_pending(s_int_pending),
      .s_int_cause  (s_int_cause),

      .timer_irq_i(clint_timer_int_i),
      .sw_irq_i   (clint_sw_int_i),
      .m_ext_irq_i(io_interrupt),
      .s_ext_irq_i(s_ext_irq_i),
`ifdef RAPT_BACKEND_VM_BRIDGE
      // Posted vector stores have already completed. Report their errors like scalar stores.
      .store_error_i((!vm_active || vm_posted) && lsu_l1d.wvalid && lsu_l1d.werr),
`else
      .store_error_i(lsu_l1d.wvalid && lsu_l1d.werr),
`endif
      .store_error_addr_i(lsu_l1d.waddr),
      .store_error_strb_i(lsu_l1d.walu),
`ifdef RAPT_V_EXTENSION
      .vector_dirty_i(retire_vset || retire_vector_dirty),
      .vector_fp_dirty_i(retire_vector_fp_dirty),
`endif

      .reset(reset)
  );

  // LSU (Load/Store Unit)
  rapt_lsu #(
      .WithCoherentDma(WithCoherentDma),
      .LateOperands(1'b1),
      .IntegerReadPorts(IOQIntegerReadPorts)
  ) lsu (
      .int_source_regs,
      .operand_read_address(ioq_operand_address),
      .operand_read_value(ioq_operand_value),
      .operand_read_valid(ioq_operand_valid),
      .completion(operand_wake),
      .local_fp_wake(local_fp_wake),
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .cancel_pending(recovery.pending),
      .cancel_valid(recovery.fast_rewind),
      .cancel_head(recovery.head),
      .cancel_owner(recovery.owner),
      .lsu_younger_busy(lsu_younger_busy),
`ifdef RAPT_BACKEND_VM_BRIDGE
      .lsu_l1d(scalar_l1d),
      .exu_l1d(scalar_mmu),
`else
      .lsu_l1d(lsu_l1d),
      .exu_l1d(exu_l1d),
`endif
      .dispatch(dispatch),
      .disp_ioq(disp_ioq),

      .exu_ioq_bcast(exu_ioq_bcast),
      .wb_accept(completion_guard_accepted[MemoryPort]),
      .rou_lsu(rou_lsu),
      .csr_bcast(csr_bcast),
      .pmp_update(pmp_update),
      .pmu_sq_full(pmu_sq_full_unused)
  );

`ifdef RAPT_RVFI
  // RVFI (RISC-V Formal Interface) output generation
  rapt_rvfi rvfi_inst (
      .clock(clock),
      .reset(reset),

      .rou_cmu  (rou_cmu),
      .csr_bcast(csr_bcast),
      .rf       (rf),

      .rd_wdata(rvfi_rd_data),

      .rvfi_valid(rvfi_valid),
      .rvfi_order(rvfi_order),
      .rvfi_insn (rvfi_insn),
      .rvfi_trap (rvfi_trap),
      .rvfi_halt (rvfi_halt),
      .rvfi_intr (rvfi_intr),
      .rvfi_mode (rvfi_mode),
      .rvfi_ixl  (rvfi_ixl),

      .rvfi_rs1_addr (rvfi_rs1_addr),
      .rvfi_rs2_addr (rvfi_rs2_addr),
      .rvfi_rs1_rdata(rvfi_rs1_rdata),
      .rvfi_rs2_rdata(rvfi_rs2_rdata),
      .rvfi_rd_addr  (rvfi_rd_addr),
      .rvfi_rd_wdata (rvfi_rd_wdata),

      .rvfi_pc_rdata(rvfi_pc_rdata),
      .rvfi_pc_wdata(rvfi_pc_wdata),

      .rvfi_mem_addr (rvfi_mem_addr),
      .rvfi_mem_rmask(rvfi_mem_rmask),
      .rvfi_mem_wmask(rvfi_mem_wmask),
      .rvfi_mem_rdata(rvfi_mem_rdata),
      .rvfi_mem_wdata(rvfi_mem_wdata)
  );
`endif

  // A draining group can accept refill while still occupied; use explicit
  // registered emptiness for I/O-fetch authorization.
  assign empty_o = !(|completion_owner.live) && rnu_operand.empty && rou_rename_empty
      && !vector_post_commit_busy;
  assign sq_empty_o = rou_lsu.sq_empty;
endmodule
`undef RAPT_BACKEND_VM_BRIDGE
