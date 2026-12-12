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
    rapt_debug_if.hart debug,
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

  typedef enum logic [2:0] {
    VM_IDLE,
    VM_CHECK,
    VM_TRANSLATE,
    VM_LOAD_CHECK,
    VM_LOAD,
    VM_LOAD_PF,
    VM_STORE,
    VM_RESPONSE
  } vector_mem_state_t;
  vector_mem_state_t vm_state;
  logic vm_bridge_idle;
  logic vm_write, vm_probe, vm_fault, vm_skip, vm_nonidempotent, vm_hmem_q;
  logic [XLEN-1:0] vm_addr, vm_paddr, vm_cause, vm_tval;
  logic [1:0] vm_size, vm_pbmt;
  logic [63:0] vm_wdata, vm_rdata;
`ifdef RAPT_H_EXTENSION
  logic vm_guest_q, vm_exec_q, vm_gptw_q;
  logic [XLEN-1:2] vm_gpaddr_q;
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
  logic vector_command_ready, vector_response_valid, vector_authorized;
  /* verilator lint_off UNUSEDSIGNAL */
  logic vector_authorize_ready;
  /* verilator lint_on UNUSEDSIGNAL */
  logic vector_cancelled, vector_kill_blocked, vector_busy, vector_response_dropped;
  logic vector_trap, vector_dirty, vector_fp_dirty, vector_fp_write, vector_mem_valid;
  logic [4:0] vector_rd, vector_fflags, vector_frs1;
  logic [XLEN-1:0] vector_cause, vector_tval, vector_result;
  logic [63:0] vector_fp_result, vector_fp_scalar;
  logic [VectorTagBits-1:0] vector_response_tag, vector_owner_tag;
  logic vector_head_valid, vector_head_safe;

  localparam int VectorIndexBits = $clog2(rapt_pkg::VectorLength) + 1;
  logic vector_mem_ready, vector_mem_write, vector_mem_probe;
  logic [XLEN-1:0] vector_mem_addr;
  logic [1:0] vector_mem_size;
  logic [63:0] vector_mem_wdata, vector_mem_rdata;
  logic [VectorTagBits-1:0] vector_mem_tag, vector_mem_rsp_tag;
  logic [VectorIndexBits-1:0] vector_mem_index, vector_mem_rsp_index;
  logic [2:0] vector_mem_field, vector_mem_rsp_field;
  logic vector_mem_rsp_valid, vector_mem_rsp_ready, vector_mem_rsp_probe;
  logic vector_mem_fault, vector_mem_nonidempotent, vector_mem_response_dropped;
  logic [XLEN-1:0] vector_mem_cause, vector_mem_tval;
  logic vector_memory_q, vector_drain_request;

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
  logic retire_vector_dirty, retire_vector_fp_dirty;
  // Only the head can receive an irrevocable grant. Hold partial-fault VS
  // updates as well as successful FP/VS updates until that instruction retires.
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe || rou_cmu.slot[0].valid) begin
      retire_vector_dirty <= 1'b0;
      retire_vector_fp_dirty <= 1'b0;
    end else if (vector_wb) begin
      retire_vector_dirty <= vector_dirty;
      retire_vector_fp_dirty <= vector_fp_dirty && !vector_trap;
    end
  end
  wire vector_issue_rewound = recovery.fast_rewind
      && `RAPT_ROB_YOUNGER(vector_issue.dest, recovery.owner, recovery.head);
  wire vector_cmd_valid = vector_issue.valid && !vector_issue_rewound;
  wire vector_younger_cancel = vector_busy && !vector_authorized
      && (recovery.redirect_valid || recovery.fast_rewind)
      && `RAPT_ROB_YOUNGER(vector_owner_tag[VectorRobBits-1:0], recovery.owner, recovery.head);
  wire vector_kill_valid = cmu_bcast.flush_pipe || vector_younger_cancel;
  wire [VectorTagBits-1:0] vector_kill_tag = vector_busy ? vector_owner_tag
      : {vector_issue.generation, vector_issue.dest};
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_ISSUE_READY, vector_cmd_valid, vector_command_ready)
`ifdef RAPT_SVA_ACTIVE
  wire vector_head_matches_owner = vector_owner_tag
      == {completion_owner.generation[rou_cmu.rob_head], rou_cmu.rob_head};
`endif
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_AUTHORIZE_AT_HEAD, vector_authorize_ready,
                  vector_head_matches_owner)
  // Vector memory reaches the irrevocable owner only after older scalar stores
  // and cache/bus activity have drained. With targeted coherence and a
  // registered memory-idle view, check quiescence directly without an extra
  // global writeback-drain handshake.
  localparam bit FastVectorMemIdle =
      RegisteredDrainCompletion && (1'(`RAPT_L1D_TARGETED_COHERENCE) != 0);
  assign vector_head_valid = bridge_head_valid;
  assign vector_drain_request = vector_busy && vector_memory_q && vector_head_valid
      && vector_owner_tag == {completion_owner.generation[rou_cmu.rob_head], rou_cmu.rob_head}
      && !vector_authorized && !cmu_bcast.flush_pipe;
  wire vector_mem_quiescent = FastVectorMemIdle
      ? (rou_lsu.sq_empty && data_idle_i)
      : (rou_lsu.sq_empty && writeback_done);
  assign vector_head_safe = !cmu_bcast.flush_pipe
      && (!vector_memory_q || (vector_drain_request && vector_mem_quiescent));
  assign vector_command_metadata = {vector_issue.uop.pc, vector_issue.prd, vector_issue.uop.rd};
  always_ff @(posedge clock) begin
    if (reset) begin
      vector_owner_tag <= '0;
      vector_memory_q <= 1'b0;
    end else if (vector_cmd_valid && vector_command_ready) begin
      vector_frs1 <= vector_issue.uop.imm[19:15];
      vector_owner_tag <= {vector_issue.generation, vector_issue.dest};
      vector_memory_q <= vector_issue.uop.imm[6:0] == 7'h07
          || vector_issue.uop.imm[6:0] == 7'h27;
    end
  end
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
      .cmd_tag({vector_issue.generation, vector_issue.dest}),
      .cmd_insn(vector_issue.uop.imm),
      .cmd_rs1(vector_issue.op1),
      .cmd_rs2(vector_issue.op2),
      .cmd_frs1(vector_fp_scalar),
      .cmd_frm(csr_bcast.frm),
      .cmd_fp_enabled(rapt_pkg::FpuEnable && csr_bcast.fs != 2'b00),
      .authorize_valid(vector_head_valid),
      .authorize_ready(vector_authorize_ready),
      .authorize_tag({completion_owner.generation[rou_cmu.rob_head], rou_cmu.rob_head}),
      .kill_valid(vector_kill_valid),
      .kill_tag(vector_kill_tag),
      .cancelled(vector_cancelled),
      .kill_blocked(vector_kill_blocked),
      .busy(vector_busy),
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
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_data_idle = data_idle_i;
  /* verilator lint_on UNUSEDSIGNAL */
  wire vector_drain_request = 1'b0;
  wire vector_response_valid = 1'b0;
  wire direct_writeback = 1'b0;
  wire rapt_pkg::completion_t direct_completion = '0;
  wire accept_vector_result = 1'b0;
  wire vector_result_ready = 1'b0;
  wire rapt_pkg::completion_t vector_completion = '0;
  wire vector_mem_valid = 1'b0;
  wire vector_mem_write = 1'b0;
  wire vector_mem_probe = 1'b0;
  wire [XLEN-1:0] vector_mem_addr = '0;
  wire [1:0] vector_mem_size = '0;
  wire [63:0] vector_mem_wdata = '0;
  wire vector_mem_rsp_ready = 1'b1;
`endif

`ifdef RAPT_H_EXTENSION
  typedef enum logic [2:0] {
    HMEM_IDLE,
    HMEM_DRAIN,
    HMEM_REQ,
    HMEM_WAIT,
    HMEM_DONE
  } hmem_state_t;
  hmem_state_t hmem_state;
  rapt_pkg::issue_packet_t hmem_issue;
  rapt_pkg::completion_t hmem_completion;
  logic hmem_issue_ready, hmem_drain_request, hmem_req_valid, hmem_response_valid, hmem_wait_ack;
  logic [BridgeRobBits-1:0] hmem_dest_q;
  logic [BridgeGenerationBits-1:0] hmem_gen_q;
  rapt_pkg::pc_t hmem_pc_q;
  logic hmem_c_q, hmem_trap_q, hmem_skip_q;
  rapt_pkg::phys_reg_t hmem_prd_q;
  rapt_pkg::arch_reg_t hmem_rd_q;
  logic [31:0] hmem_insn_q;
  logic [XLEN-1:0] hmem_op1_q, hmem_op2_q, hmem_tval_q, hmem_result_q, hmem_load_ext;
  logic [5:0] hmem_cause_q;
  wire hmem_write = hmem_insn_q[25];
  wire [1:0] hmem_size = hmem_insn_q[27:26];
  wire hmem_unsigned = hmem_insn_q[20];
  wire hmem_exec = !hmem_write && hmem_insn_q[21];
  wire [1:0] hmem_pmm_sel = csr_bcast.hstatus_spvp ? csr_bcast.henvcfg_pmm
      : (csr_bcast.priv == `RAPT_PRIV_U ? csr_bcast.hstatus_hupmm : csr_bcast.senvcfg_pmm);
  wire [1:0] hmem_pmm_eff = (hmem_exec || csr_bcast.mxr || csr_bcast.vs_mxr) ? 2'b00 : hmem_pmm_sel;
  wire hmem_owner_match = bridge_head_valid
      && {completion_owner.generation[rou_cmu.rob_head], rou_cmu.rob_head}
         == {hmem_gen_q, hmem_dest_q};
  assign hmem_issue_ready = hmem_state == HMEM_IDLE;
  assign hmem_drain_request = hmem_state == HMEM_DRAIN && hmem_owner_match && !cmu_bcast.flush_pipe;
  // A flush resets HMEM_REQ on this edge; the VM bridge must not accept the
  // request, or it would perform the access and wait for a missing ack.
  assign hmem_req_valid = hmem_state == HMEM_REQ && !cmu_bcast.flush_pipe;
  assign hmem_response_valid = hmem_state == HMEM_DONE;
  assign hmem_wait_ack = hmem_state == HMEM_WAIT;

  always_comb begin
    unique case (hmem_size)
      2'd0: hmem_load_ext = XLEN'(hmem_unsigned ? {56'b0, vm_rdata[7:0]}
                                                : {{56{vm_rdata[7]}}, vm_rdata[7:0]});
      2'd1: hmem_load_ext = XLEN'(hmem_unsigned ? {48'b0, vm_rdata[15:0]}
                                                : {{48{vm_rdata[15]}}, vm_rdata[15:0]});
      2'd2: hmem_load_ext = XLEN'(hmem_unsigned ? {32'b0, vm_rdata[31:0]}
                                                : {{32{vm_rdata[31]}}, vm_rdata[31:0]});
      default: hmem_load_ext = XLEN'(vm_rdata);
    endcase
  end

  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) begin
      hmem_state <= HMEM_IDLE;
      hmem_trap_q <= 1'b0;
      hmem_skip_q <= 1'b0;
      hmem_cause_q <= '0;
      hmem_tval_q <= '0;
      hmem_result_q <= '0;
    end else begin
      unique case (hmem_state)
        HMEM_IDLE:
        if (hmem_issue.valid) begin
          hmem_dest_q <= hmem_issue.dest;
          hmem_gen_q <= hmem_issue.generation;
          hmem_pc_q <= hmem_issue.uop.pc;
          hmem_c_q <= hmem_issue.uop.c;
          hmem_prd_q <= hmem_issue.prd;
          hmem_rd_q <= hmem_issue.uop.rd;
          hmem_insn_q <= hmem_issue.uop.imm;
          hmem_op1_q <= hmem_issue.op1;
          hmem_op2_q <= hmem_issue.op2;
          hmem_state <= HMEM_DRAIN;
        end
        HMEM_DRAIN:
        if (hmem_drain_request && rou_lsu.sq_empty && writeback_done) begin
          hmem_state <= HMEM_REQ;
        end
        HMEM_REQ: if (vm_state == VM_IDLE) hmem_state <= HMEM_WAIT;
        HMEM_WAIT:
        if (vm_state == VM_RESPONSE && vm_hmem_q) begin
          hmem_trap_q <= vm_fault;
          hmem_skip_q <= !vm_fault && vm_skip;
          hmem_cause_q <= 6'(vm_cause);
          hmem_tval_q <= vm_tval;
          hmem_result_q <= vm_fault ? {1'b1, vm_gptw_q, vm_gpaddr_q}
              : (hmem_write ? '0 : hmem_load_ext);
          hmem_state <= HMEM_DONE;
        end
        HMEM_DONE: if (completion_guard_accepted[IntegerSystemPort]) hmem_state <= HMEM_IDLE;
        default: hmem_state <= HMEM_IDLE;
      endcase
    end
  end

  always_comb begin
    hmem_completion = '0;
    hmem_completion.valid = hmem_response_valid;
    hmem_completion.dest = hmem_dest_q;
    hmem_completion.generation = hmem_gen_q;
    hmem_completion.pc = hmem_pc_q;
    hmem_completion.npc = hmem_trap_q
        ? `RAPT_PC_LEGALIZE(XLEN, `RAPT_PC_BITS_OF(XLEN), csr_bcast.tvec)
        : hmem_pc_q + rapt_pkg::pc_t'(hmem_c_q ? 2 : 4);
    hmem_completion.prd = hmem_prd_q;
    hmem_completion.rd = hmem_rd_q;
    hmem_completion.result = hmem_result_q;
    hmem_completion.trap = hmem_trap_q;
    hmem_completion.cause = hmem_cause_q;
    hmem_completion.tval = hmem_tval_q;
    hmem_completion.difftest_skip = hmem_skip_q;
    hmem_completion.updates.control_flow = 1'b1;
    hmem_completion.updates.system_state = 1'b1;
    hmem_completion.updates.exception = 1'b1;
  end
`else
  wire hmem_drain_request = 1'b0;
  wire hmem_req_valid = 1'b0;
  wire hmem_response_valid = 1'b0;
  wire rapt_pkg::completion_t hmem_completion = '0;
  wire hmem_write = 1'b0;
  wire [1:0] hmem_size = 2'b00;
  wire [XLEN-1:0] hmem_op1_q = '0;
  wire [XLEN-1:0] hmem_op2_q = '0;
  wire hmem_wait_ack = 1'b1;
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

  // One serialized vector element or hypervisor memory op owns L1D/MMU until
  // its final response. Preceding drain excludes scalar requests.
  logic [7:0] vm_context_version;
  logic [3:0] vm_size_m1, vm_access_size_m1, vm_bare_fault_offset;
  logic [4:0] vm_store_alu, vm_load_alu;
  logic [7:0] vm_strobe;
  logic vm_bare_fault, vm_active, vm_wide_split, vm_high_word;
  logic vm_unaligned, vm_idle_unaligned, vm_preflight, vm_last_byte;
  logic [2:0] vm_byte;
  logic [1:0] vm_idle_size;
  logic [2:0] vm_idle_size_m1;
  logic [XLEN-1:0] vm_idle_raw_addr, vm_idle_addr;
  logic [XLEN-1:0] vm_access_addr, vm_beat_addr, vm_piece_tval;
  logic [63:0] vm_load_data, vm_store_data;
  wire vm_req_valid = hmem_req_valid || vector_mem_valid;
  assign vm_idle_raw_addr = hmem_req_valid ? hmem_op1_q : vector_mem_addr;
  assign vm_idle_size = hmem_req_valid ? hmem_size : vector_mem_size;
  assign vm_idle_size_m1 = (3'(1) << vm_idle_size) - 1'b1;
  assign vm_idle_unaligned = (hmem_req_valid || rapt_pkg::VectorMisaligned)
      && (vm_idle_addr[2:0] & vm_idle_size_m1) != 0;
  assign vm_wide_split = !vm_unaligned && XLEN == 32 && vm_size == 3;
  assign vm_last_byte = vm_byte == vm_size_m1[2:0];
  assign vm_access_size_m1 = vm_unaligned ? 4'd0 : vm_size_m1;
  assign vm_access_addr = vm_addr + XLEN'(vm_unaligned ? vm_byte : 3'd0);
  assign vm_beat_addr = vm_access_addr + XLEN'(vm_wide_split && vm_high_word ? 4 : 0);
  assign vm_piece_tval = !vm_hmem_q ? vm_access_addr
      : (vm_access_addr[XLEN-1:12] == vm_addr[XLEN-1:12]
          ? vm_addr : {vm_access_addr[XLEN-1:12], 12'b0});
  assign vm_load_data = 64'(lsu_l1d.rdata >> (8 * vm_beat_addr[$clog2(XLEN/8)-1:0]));
  assign vm_store_data = vm_wdata >> (vm_unaligned ? (8 * vm_byte)
      : (vm_wide_split && vm_high_word ? 32 : 0));
  rapt_pkg::mem_context_t vm_context;
  pmp_state_if #(.XLEN(XLEN)) vector_pmp ();

  rapt_pmp_state vector_pmp_state (
      .clock(clock),
      .reset(reset),
      .update(pmp_update),
      .state(vector_pmp)
  );
  rapt_ioq_store_check #(
      .XLEN(XLEN)
  ) vector_store_check (
      .store_context(vm_context),
      .pmp_state(vector_pmp),
      .store_addr(vm_access_addr),
      .store_size_m1(vm_access_size_m1),
      .store_valid(vm_state == VM_CHECK && vm_write),
      .store_mmu(1'b0),
      .cmo_mgmt(1'b0),
      .store_bare_fault_offset(vm_bare_fault_offset),
      .store_bare_pmp_trap(vm_bare_fault)
  );

  assign vm_size_m1 = (4'(1) << vm_size) - 1'b1;
  always_comb begin
    case (vm_unaligned ? 2'd0 : vm_size)
      0: begin
        vm_store_alu = `RAPT_SB_WSTRB;
        vm_load_alu = `RAPT_ALU_LBU_;
        vm_strobe = 8'h01;
      end
      1: begin
        vm_store_alu = `RAPT_SH_WSTRB;
        vm_load_alu = `RAPT_ALU_LHU_;
        vm_strobe = 8'h03;
      end
      2: begin
        vm_store_alu = `RAPT_SW_WSTRB;
        vm_load_alu = XLEN == 64 ? `RAPT_ALU_LWU_ : `RAPT_ALU_LW__;
        vm_strobe = 8'h0f;
      end
      default: begin
        vm_store_alu = `RAPT_SD_WSTRB;
        vm_load_alu = `RAPT_ALU_LD__;
        vm_strobe = 8'hff;
      end
    endcase
  end
`ifdef RAPT_SSNPM
  localparam bit VectorPointerMasking = XLEN == 64;
`elsif RAPT_SMNPM
  localparam bit VectorPointerMasking = XLEN == 64;
`else
  localparam bit VectorPointerMasking = 1'b0;
`endif
  if (VectorPointerMasking) begin : g_vm_pmm
    logic [1:0] vm_pmm_live;
    logic vm_pmm_sext_live;
`ifdef RAPT_H_EXTENSION
    assign vm_pmm_live = hmem_req_valid ? hmem_pmm_eff : csr_bcast.data_pmm;
    assign vm_pmm_sext_live = hmem_req_valid ? csr_bcast.vsatp_en : csr_bcast.data_pmm_sext;
`else
    assign vm_pmm_live = csr_bcast.data_pmm;
    assign vm_pmm_sext_live = csr_bcast.data_pmm_sext;
`endif
    assign vm_idle_addr = XLEN'(rapt_pkg::mask_pointer(
        64'(vm_idle_raw_addr), vm_pmm_live, vm_pmm_sext_live
    ));
  end else begin : g_no_vm_pmm
    assign vm_idle_addr = vm_idle_raw_addr;
  end
  logic vm_page_hit, vm_read_physical_q;
  logic vm_posted_q, vm_store_q_valid;
  logic [63:0] vm_posted_wdata_q, vm_store_q_wdata;
  logic [XLEN-1:0] vm_store_q_paddr;
  logic vm_b_pending_q, vm_b_arm_q, vm_pf_buf_valid_q;
  logic [XLEN-1:0] vm_b_paddr_q, vm_b_arm_paddr_q, vm_pf_buf_paddr_q;
  logic [63:0] vm_pf_buf_data_q;
  logic vm_posted_store_ready, vm_pf_buf_hit, vm_b_hit, vm_pf_a_hit, vm_load_pf_hit;
  logic vm_b_valid;
  logic [XLEN-1:0] vm_b_addr;
  assign vm_wdata = vm_hmem_q ? 64'(hmem_op2_q) : vm_posted_q ? vm_posted_wdata_q : vector_mem_wdata;
  // Complete successful aligned vector beats on L1D acknowledgement. The
  // ordinary response registers still absorb backpressure and every fault.
  assign vm_bridge_idle = vm_state == VM_IDLE && !vm_b_pending_q;
  wire vm_cached_probe = vm_state == VM_IDLE && !vm_b_pending_q && !hmem_req_valid
      && vector_mem_valid && vector_mem_probe && vm_page_hit;
  assign vm_active = (vm_state != VM_IDLE && vm_state != VM_RESPONSE) || vm_b_pending_q;
  wire vm_load_return = vm_state == VM_LOAD && lsu_l1d.rready && !lsu_l1d.trap;
  wire vm_store_return = vm_state == VM_STORE && !vm_posted_q && lsu_l1d.wready && !lsu_l1d.werr;
  wire vm_direct_return = !vm_hmem_q && !vm_unaligned && !vm_wide_split
      && (vm_load_return || vm_store_return);
`ifdef RAPT_V_EXTENSION
  logic [VectorTagBits-1:0] vm_tag;
  logic [VectorIndexBits-1:0] vm_index;
  logic [2:0] vm_field;
  assign vm_tag = vector_mem_tag;
  assign vm_index = vector_mem_index;
  assign vm_field = vector_mem_field;
  assign vector_mem_ready = !hmem_req_valid
      && ((vm_state == VM_IDLE && !vm_b_pending_q) || vm_posted_store_ready || vm_load_pf_hit);
  assign vector_mem_rsp_valid = (vm_state == VM_RESPONSE && !vm_hmem_q)
      || vm_direct_return || vm_cached_probe || vm_posted_store_ready || vm_load_pf_hit;
  assign vector_mem_rsp_tag = vm_tag;
  assign vector_mem_rsp_index = vm_index;
  assign vector_mem_rsp_field = vm_field;
  assign vector_mem_rsp_probe = vm_cached_probe
      || (!vm_posted_store_ready && !vm_load_pf_hit && vm_probe);
  assign vector_mem_rdata = vm_pf_buf_hit ? vm_pf_buf_data_q
      : vm_b_hit ? 64'(lsu_l1d.rdata_b)
      : ((vm_direct_return && vm_load_return) || vm_pf_a_hit) ? vm_load_data : vm_rdata;
  assign vector_mem_fault = !vm_cached_probe && !vm_posted_store_ready && !vm_load_pf_hit
      && vm_fault;
  assign vector_mem_nonidempotent = !vm_cached_probe && !vm_posted_store_ready && !vm_load_pf_hit
      && (vm_direct_return && vm_load_return ? lsu_l1d.rnonidempotent : vm_nonidempotent);
  assign vector_mem_cause = vm_cause;
  assign vector_mem_tval = vm_tval;
`endif

  logic vm_store_checked, vm_store_failed, vm_store_device, vm_store_split_device;
  logic vm_hmem_nc_misaligned_load, vm_hmem_nc_misaligned_store;
  logic [XLEN-1:0] vm_checked_pa, vm_store_cause;
  logic [1:0] vm_checked_pbmt;
`ifdef RAPT_H_EXTENSION
  assign vm_hmem_nc_misaligned_load = vm_hmem_q && vm_unaligned && lsu_l1d.rpbmt == 2'b01;
`else
  assign vm_hmem_nc_misaligned_load = 1'b0;
`endif
  assign vm_hmem_nc_misaligned_store = vm_hmem_q && vm_unaligned && vm_checked_pbmt == 2'b01;
  assign vm_store_checked = (vm_state == VM_CHECK && vm_write && !vm_context.mmu_en)
      || (vm_state == VM_TRANSLATE && vm_write && exu_l1d.ready);
  assign vm_checked_pa = vm_context.mmu_en ? exu_l1d.paddr
      : rapt_pkg::canonical_paddr(vm_access_addr);
  assign vm_checked_pbmt = vm_context.mmu_en ? exu_l1d.pbmt : '0;
  assign vm_store_device = rapt_pkg::addr_device(vm_checked_pa) || vm_checked_pbmt == 2'b10;
  assign vm_store_split_device = vm_store_device && (vm_unaligned || (vm_wide_split && !vm_probe));
  assign vm_store_failed = vm_context.mmu_en ? exu_l1d.trap
      || !rapt_pkg::addr_data_span_capable(vm_checked_pa, vm_access_size_m1, 1'b1)
      || !rapt_pkg::addr_device_width_capable(vm_checked_pa, vm_access_size_m1)
      : vm_bare_fault;
  assign vm_store_cause = vm_context.mmu_en && exu_l1d.trap ? XLEN'(exu_l1d.cause)
      : XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT);

  wire vm_guest_pbmte = (csr_bcast.hgatp_en && csr_bcast.menvcfg_pbmte)
      || (csr_bcast.vsatp_en && csr_bcast.henvcfg_pbmte);
  wire [1:0] vm_host_eff_priv = (csr_bcast.priv == `RAPT_PRIV_M && csr_bcast.mprv)
      ? csr_bcast.mpp : csr_bcast.priv;
  rapt_pkg::mem_context_t vm_next_context;
  always_comb begin
    if (hmem_req_valid) begin
      vm_next_context = '{
          mmu_en: csr_bcast.vsatp_en || csr_bcast.hgatp_en,
          eff_priv: csr_bcast.hstatus_spvp ? `RAPT_PRIV_S : `RAPT_PRIV_U,
          sum: csr_bcast.vs_sum,
          mxr: csr_bcast.mxr || csr_bcast.vs_mxr,
          pbmte: vm_guest_pbmte,
          asid: csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0,
          version: vm_context_version
      };
    end else if (csr_bcast.eff_data_guest) begin
      vm_next_context = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv: vm_host_eff_priv,
          sum: csr_bcast.vs_sum,
          mxr: csr_bcast.mxr || csr_bcast.vs_mxr,
          pbmte: vm_guest_pbmte,
          asid: csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0,
          version: vm_context_version
      };
    end else begin
      vm_next_context = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv: vm_host_eff_priv,
          sum: csr_bcast.sum,
          mxr: csr_bcast.mxr,
          pbmte: csr_bcast.menvcfg_pbmte,
          asid: csr_bcast.satp_asid,
          version: vm_context_version
      };
    end
  end

  // Only host mappings to ordinary PMEM qualify. An aligned 4 KiB PMP grain
  // has uniform permissions throughout a page. Finer-grain configurations
  // always perform the original beat check, including overlapping NA4 entries.
  typedef struct packed {
    rapt_pkg::mem_context_t context_key;
    logic [`RAPT_CSR_SATP_PPN_W-1:0] root;
    logic [1:0] priv;
    logic [1:0] pmm;
    logic pmm_sext;
  } vm_page_context_t;
  vm_page_context_t vm_page_context, vm_page_context_q;
  assign vm_page_context = {
    vm_next_context, csr_bcast.satp_ppn, csr_bcast.priv, csr_bcast.data_pmm, csr_bcast.data_pmm_sext
  };
  localparam bit VmPageCache = XLEN == 64 && `RAPT_PMP_GRANULARITY_LOG2 >= 12;
  logic vm_rpage_valid_q, vm_wpage_valid_q, vm_fill_allowed_q;
  logic [XLEN-1:12] vm_rvpn_q, vm_rppn_q, vm_wvpn_q, vm_wppn_q;
  wire vm_page_clear = cmu_bcast.flush_pipe || cmu_bcast.mem_context_invalidate
      || cmu_bcast.sfence_valid || pmp_update.addr_we || (|pmp_update.cfg_we)
      || csr_bcast.eff_data_guest || hmem_req_valid;
  // A translated 64-bit aligned vector load can obtain a candidate PPN on the
  // translation port using its non-writing CMO lookup. Valid host PTEs with W
  // also have R. L1D must still check *read* PMP/PMA on that PA before it can
  // enter the cache. On denial or a special mapping the virtual load owns the verdict.
  wire vm_translate_read = VmPageCache && !vm_page_clear && vm_next_context.mmu_en
      && !hmem_req_valid && !vector_mem_write && vm_idle_size == 3 && vm_idle_addr[2:0] == 0;
  wire vm_page_load = vm_load_return && (!vm_context.mmu_en || vm_read_physical_q)
      && !lsu_l1d.rnonidempotent;
  wire vm_page_store = vm_store_checked && !vm_store_failed && !vm_store_device
      && vm_checked_pbmt == 0;
  wire [XLEN-1:0] vm_fill_pa = vm_write ? vm_checked_pa
      : vm_read_physical_q ? vm_paddr : rapt_pkg::canonical_paddr(vm_addr);
  wire vm_page_fill = vm_fill_allowed_q && VmPageCache
      && !vm_hmem_q && vm_size == 3 && vm_addr[2:0] == 0
      && vm_page_context_q == vm_page_context && (vm_page_load || vm_page_store)
      && rapt_pkg::addr_in_pmem({vm_fill_pa[XLEN-1:12], 12'h000})
      && rapt_pkg::addr_in_pmem({vm_fill_pa[XLEN-1:12], 12'hfff});
  wire vm_rpage_hit = vm_rpage_valid_q && vm_rvpn_q == vm_idle_addr[XLEN-1:12];
  wire vm_wpage_hit = vm_wpage_valid_q && vm_wvpn_q == vm_idle_addr[XLEN-1:12];
  assign vm_page_hit = !vm_page_clear && vm_page_context_q == vm_page_context
      && (vector_mem_write ? vm_wpage_hit : vm_rpage_hit)
      && vm_idle_size == 3 && vm_idle_addr[2:0] == 0;
  wire [XLEN-1:12] vm_hit_ppn = vector_mem_write ? vm_wppn_q : vm_rppn_q;
  always_ff @(posedge clock) begin
    if (vm_state == VM_IDLE && vm_req_valid && !vm_page_hit) vm_page_context_q <= vm_page_context;
    if (reset || vm_page_clear || (vm_state != VM_IDLE && vm_page_context_q != vm_page_context))
      vm_fill_allowed_q <= 0;
    else if (vm_state == VM_IDLE && vm_req_valid) vm_fill_allowed_q <= 1;
    if (reset || vm_page_clear) begin
      vm_rpage_valid_q <= 1'b0;
      vm_wpage_valid_q <= 1'b0;
    end else if (vm_page_fill) begin
      if (vm_write) begin
        vm_wpage_valid_q <= 1'b1;
        vm_wvpn_q <= vm_addr[XLEN-1:12];
        vm_wppn_q <= vm_fill_pa[XLEN-1:12];
      end else begin
        vm_rpage_valid_q <= 1'b1;
        vm_rvpn_q <= vm_addr[XLEN-1:12];
        vm_rppn_q <= vm_fill_pa[XLEN-1:12];
      end
    end else if (vm_page_context_q != vm_page_context) begin
      vm_rpage_valid_q <= 1'b0;
      vm_wpage_valid_q <= 1'b0;
    end
  end

  localparam bit VmPostedStoreEnable = VmPageCache && rapt_pkg::L2LinkConfig.cache
      && (`RAPT_L1D_WRITEBACK != 0);
`ifdef RAPT_LSU_HUM
  localparam bit VmLoadPrefetchB = VmPageCache;
`else
  localparam bit VmLoadPrefetchB = 1'b0;
`endif
  wire [XLEN-1:0] vm_idle_paddr = {vm_hit_ppn, vm_idle_addr[11:0]};
  wire vm_posted_store_eligible = VmPostedStoreEnable && !hmem_req_valid
      && vector_mem_valid && vector_mem_write && !vector_mem_probe && vm_page_hit;
  assign vm_posted_store_ready = vm_posted_store_eligible && !vm_b_pending_q
      && (vm_state == VM_IDLE || (vm_state == VM_STORE && vm_posted_q && !vm_store_q_valid));
  wire vm_load_fast_req = VmPageCache && !hmem_req_valid
      && (vm_state == VM_IDLE || vm_state == VM_LOAD_PF)
      && vector_mem_valid && !vector_mem_write && !vector_mem_probe && vm_page_hit;
  assign vm_pf_buf_hit = vm_load_fast_req && vm_pf_buf_valid_q
      && vm_pf_buf_paddr_q == vm_idle_paddr;
  assign vm_b_hit = VmLoadPrefetchB && vm_load_fast_req && !vm_pf_buf_hit
      && vm_b_pending_q && lsu_l1d.rready_b && vm_b_paddr_q == vm_idle_paddr;
  assign vm_pf_a_hit = vm_load_fast_req && !vm_pf_buf_hit && !vm_b_hit
      && vm_state == VM_LOAD_PF && lsu_l1d.rready && !lsu_l1d.trap
      && !lsu_l1d.rnonidempotent && vm_paddr == vm_idle_paddr;
  assign vm_load_pf_hit = vm_pf_buf_hit || vm_b_hit || vm_pf_a_hit;
  wire vm_load_page_valid = VmPageCache && vm_rpage_valid_q
      && !vm_page_clear && vm_page_context_q == vm_page_context;
  wire vm_load_stream_ok = vm_load_page_valid && !vm_hmem_q && !vm_write && !vm_probe
      && !vm_unaligned && !vm_wide_split && vm_size == 2'd3 && vm_read_physical_q;
  assign vm_b_valid = vm_b_pending_q || vm_b_arm_q;
  assign vm_b_addr = vm_b_pending_q ? vm_b_paddr_q : vm_b_arm_paddr_q;
  wire vm_pf_buf_invalidate = vm_page_clear || !vm_load_page_valid
      || (vector_mem_valid && vector_mem_write) || hmem_req_valid;

  always_ff @(posedge clock) begin
    if (reset) vm_context_version <= '0;
    else if (cmu_bcast.mem_context_invalidate) vm_context_version <= vm_context_version + 1'b1;
  end
  always_ff @(posedge clock) begin
    if (reset) begin
      vm_state <= VM_IDLE;
      vm_context <= '0;
      vm_hmem_q <= 1'b0;
      vm_write <= 1'b0;
      vm_probe <= 1'b0;
      vm_size <= '0;
      vm_addr <= '0;
      vm_unaligned <= 1'b0;
      vm_fault <= 1'b0;
      vm_skip <= 1'b0;
      vm_nonidempotent <= 1'b0;
      vm_cause <= '0;
      vm_tval <= '0;
      vm_rdata <= '0;
      vm_paddr <= '0;
      vm_pbmt <= '0;
      vm_high_word <= 1'b0;
      vm_byte <= '0;
      vm_preflight <= 1'b0;
      vm_read_physical_q <= 0;
      vm_posted_q <= 1'b0;
      vm_posted_wdata_q <= '0;
      vm_store_q_valid <= 1'b0;
      vm_store_q_paddr <= '0;
      vm_store_q_wdata <= '0;
      vm_b_pending_q <= 1'b0;
      vm_b_arm_q <= 1'b0;
      vm_b_paddr_q <= '0;
      vm_b_arm_paddr_q <= '0;
      vm_pf_buf_valid_q <= 1'b0;
      vm_pf_buf_paddr_q <= '0;
      vm_pf_buf_data_q <= '0;
`ifdef RAPT_H_EXTENSION
      vm_guest_q <= 1'b0;
      vm_exec_q <= 1'b0;
      vm_gpaddr_q <= '0;
      vm_gptw_q <= 1'b0;
`endif
    end else if (cmu_bcast.flush_pipe && (vm_hmem_q || vm_state == VM_LOAD_PF)) begin
      vm_state <= VM_IDLE;
      vm_hmem_q <= 1'b0;
      vm_b_pending_q <= 1'b0;
      vm_b_arm_q <= 1'b0;
      vm_pf_buf_valid_q <= 1'b0;
    end else begin
      if (vm_pf_buf_invalidate) vm_pf_buf_valid_q <= 1'b0;
      if (vm_page_clear || !vm_load_page_valid || vector_response_valid) vm_b_arm_q <= 1'b0;
      if (vm_b_pending_q) begin
        vm_b_pending_q <= 1'b0;
        if (lsu_l1d.rready_b && !vm_b_hit && !vm_pf_buf_invalidate && !vector_response_valid) begin
          vm_pf_buf_valid_q <= 1'b1;
          vm_pf_buf_paddr_q <= vm_b_paddr_q;
          vm_pf_buf_data_q <= 64'(lsu_l1d.rdata_b);
        end
      end
      case (vm_state)
        VM_IDLE:
        if (vm_posted_store_ready && vector_mem_rsp_ready) begin
          vm_posted_q <= 1'b1;
          vm_posted_wdata_q <= vector_mem_wdata;
          vm_read_physical_q <= 1'b0;
          vm_context <= vm_next_context;
          vm_hmem_q <= 1'b0;
          vm_write <= 1'b1;
          vm_probe <= 1'b0;
          vm_size <= 2'd3;
          vm_addr <= vm_idle_addr;
          vm_unaligned <= 1'b0;
          vm_fault <= 1'b0;
          vm_skip <= 1'b0;
          vm_high_word <= 1'b0;
          vm_byte <= '0;
          vm_preflight <= 1'b0;
          vm_nonidempotent <= 1'b0;
          vm_paddr <= vm_idle_paddr;
          vm_pbmt <= '0;
          vm_b_arm_q <= 1'b0;
          vm_pf_buf_valid_q <= 1'b0;
          vm_state <= VM_STORE;
        end else if (vm_load_pf_hit && vector_mem_rsp_ready) begin
          if (vm_pf_buf_hit) begin
            if (!(vm_b_pending_q && lsu_l1d.rready_b && !vm_pf_buf_invalidate
                  && !vector_response_valid))
              vm_pf_buf_valid_q <= 1'b0;
            if (!vm_b_pending_q && vm_idle_paddr[5:3] != 3'b111 && !vector_response_valid) begin
              vm_paddr <= {vm_idle_paddr[XLEN-1:6], vm_idle_paddr[5:3] + 3'd1, 3'b000};
              vm_b_arm_q <= VmLoadPrefetchB && (vm_idle_paddr[5:3] < 3'd6);
              vm_b_arm_paddr_q <= {vm_idle_paddr[XLEN-1:6], vm_idle_paddr[5:3] + 3'd2, 3'b000};
              vm_read_physical_q <= 1'b1;
              vm_write <= 1'b0;
              vm_probe <= 1'b0;
              vm_size <= 2'd3;
              vm_unaligned <= 1'b0;
              vm_hmem_q <= 1'b0;
              vm_state <= VM_LOAD_PF;
            end
          end else if (vm_b_hit && vm_b_paddr_q[5:3] != 3'b111 && !vector_response_valid) begin
            vm_paddr <= {vm_b_paddr_q[XLEN-1:6], vm_b_paddr_q[5:3] + 3'd1, 3'b000};
            vm_b_arm_q <= VmLoadPrefetchB && (vm_b_paddr_q[5:3] < 3'd6);
            vm_b_arm_paddr_q <= {vm_b_paddr_q[XLEN-1:6], vm_b_paddr_q[5:3] + 3'd2, 3'b000};
            vm_read_physical_q <= 1'b1;
            vm_write <= 1'b0;
            vm_probe <= 1'b0;
            vm_size <= 2'd3;
            vm_unaligned <= 1'b0;
            vm_hmem_q <= 1'b0;
            vm_state <= VM_LOAD_PF;
          end
        end else if (vm_req_valid && !vm_b_pending_q
                     && !(vm_cached_probe && vector_mem_rsp_ready)) begin
          vm_posted_q <= 1'b0;
          vm_b_arm_q <= 1'b0;
          vm_pf_buf_valid_q <= 1'b0;
          vm_read_physical_q <= vm_page_hit && !vector_mem_write;
          vm_context <= vm_next_context;
          vm_hmem_q <= hmem_req_valid;
          vm_write <= hmem_req_valid ? hmem_write : vector_mem_write;
          vm_probe <= !hmem_req_valid && vector_mem_probe;
          vm_size <= vm_idle_size;
          vm_addr <= vm_idle_addr;
          vm_unaligned <= vm_idle_unaligned;
`ifdef RAPT_H_EXTENSION
          vm_guest_q <= hmem_req_valid || csr_bcast.eff_data_guest;
          vm_exec_q <= hmem_req_valid && hmem_exec;
          vm_gpaddr_q <= '0;
          vm_gptw_q <= 1'b0;
`endif
          vm_fault <= 1'b0;
          vm_skip <= 1'b0;
          vm_high_word <= 1'b0;
          vm_byte <= '0;
          vm_preflight <= vm_idle_unaligned;
          vm_cause <= (hmem_req_valid ? hmem_write : vector_mem_write)
              ? XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT) : XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT);
          vm_tval <= vm_idle_addr;
          vm_nonidempotent <= 1'b0;
          vm_rdata <= '0;
          if (vm_page_hit) begin
            vm_paddr <= vm_idle_paddr;
            vm_pbmt <= '0;
            vm_b_arm_q <= VmLoadPrefetchB && !hmem_req_valid && !vector_mem_write
                && !vector_mem_probe && !vm_idle_unaligned && vm_idle_size == 2'd3
                && vm_idle_paddr[5:3] != 3'b111 && !vector_response_valid;
            vm_b_arm_paddr_q <= {vm_idle_paddr[XLEN-1:6], vm_idle_paddr[5:3] + 3'd1, 3'b000};
            vm_state <= vector_mem_probe ? VM_RESPONSE : vector_mem_write ? VM_STORE : VM_LOAD;
          end else if (!hmem_req_valid && !vm_idle_unaligned) begin
            if (!vector_mem_write && vm_translate_read) vm_state <= VM_TRANSLATE;
            else if (!vector_mem_write)
              vm_state <= XLEN == 32 && vm_idle_size == 3 ? VM_LOAD_CHECK : VM_LOAD;
            else vm_state <= vm_next_context.mmu_en ? VM_TRANSLATE : VM_CHECK;
          end else vm_state <= VM_CHECK;
        end
        VM_CHECK: begin
          if (!vm_write) vm_state <= vm_wide_split || vm_unaligned ? VM_LOAD_CHECK : VM_LOAD;
          else if (vm_context.mmu_en) vm_state <= VM_TRANSLATE;
        end
        VM_TRANSLATE:
        if (!vm_write && exu_l1d.ready) begin
          vm_read_physical_q <= !exu_l1d.trap && exu_l1d.pbmt == 0
              && rapt_pkg::addr_in_pmem(exu_l1d.paddr);
          vm_paddr <= exu_l1d.paddr;
          vm_state <= VM_LOAD;
        end
        VM_LOAD_CHECK:
        if (lsu_l1d.rready) begin
          vm_nonidempotent <= lsu_l1d.rnonidempotent;
          if (lsu_l1d.trap || (lsu_l1d.rnonidempotent && (vm_unaligned || !vm_probe))
              || vm_hmem_nc_misaligned_load) begin
            vm_fault <= 1'b1;
            vm_cause <= lsu_l1d.trap ? lsu_l1d.cause
                : (lsu_l1d.rnonidempotent ? XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT)
                                          : XLEN'(`RAPT_CAUSE_LOAD_MISALIGNED));
            vm_tval <= vm_piece_tval;
`ifdef RAPT_H_EXTENSION
            vm_gpaddr_q <= lsu_l1d.trap ? lsu_l1d.gpaddr : '0;
            vm_gptw_q <= lsu_l1d.trap ? lsu_l1d.gptw : 1'b0;
`endif
            vm_state <= VM_RESPONSE;
          end else if (vm_unaligned && !vm_last_byte) vm_byte <= vm_byte + 1'b1;
          else begin
            vm_byte <= '0;
            vm_state <= vm_probe ? VM_RESPONSE : VM_LOAD;
          end
        end
        VM_LOAD:
        if (lsu_l1d.rready) begin
          vm_fault <= lsu_l1d.trap;
          vm_cause <= lsu_l1d.cause;
          vm_nonidempotent <= lsu_l1d.rnonidempotent;
          if (lsu_l1d.trap) begin
            vm_tval <= vm_hmem_q ? vm_piece_tval : vm_beat_addr;
`ifdef RAPT_H_EXTENSION
            vm_gpaddr_q <= lsu_l1d.gpaddr;
            vm_gptw_q <= lsu_l1d.gptw;
`endif
            vm_b_arm_q <= 1'b0;
            vm_state <= VM_RESPONSE;
          end else if (vm_unaligned) begin
            vm_skip <= vm_skip || lsu_l1d.difftest_skip;
            vm_rdata[8*vm_byte+:8] <= vm_load_data[7:0];
            if (vm_last_byte) begin
              vm_b_arm_q <= 1'b0;
              vm_state <= VM_RESPONSE;
            end else vm_byte <= vm_byte + 1'b1;
          end else if (vm_wide_split && !vm_high_word) begin
            vm_skip <= vm_skip || lsu_l1d.difftest_skip;
            vm_rdata[31:0] <= 32'(lsu_l1d.rdata);
            vm_high_word <= 1'b1;
          end else begin
            vm_skip <= vm_skip || lsu_l1d.difftest_skip;
            if (vm_wide_split) vm_rdata[63:32] <= 32'(lsu_l1d.rdata);
            else vm_rdata <= vm_load_data;
            vm_b_arm_q <= 1'b0;
            if (vm_direct_return && vector_mem_rsp_ready) begin
              if (vm_load_stream_ok && !lsu_l1d.rnonidempotent && !vector_response_valid) begin
                if (vm_b_arm_q && !vm_b_pending_q) begin
                  vm_b_pending_q <= 1'b1;
                  vm_b_paddr_q <= vm_b_arm_paddr_q;
                  vm_state <= VM_IDLE;
                end else if (!VmLoadPrefetchB && vm_paddr[5:3] != 3'b111) begin
                  vm_paddr <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd1, 3'b000};
                  vm_state <= VM_LOAD_PF;
                end else vm_state <= VM_IDLE;
              end else vm_state <= VM_IDLE;
            end else vm_state <= VM_RESPONSE;
          end
        end
        VM_LOAD_PF:
        if (lsu_l1d.rready) begin
          if (lsu_l1d.trap || lsu_l1d.rnonidempotent || vm_pf_buf_invalidate) begin
            vm_b_arm_q <= 1'b0;
            vm_state <= VM_IDLE;
          end else if (vm_pf_a_hit && vector_mem_rsp_ready) begin
            if (vm_b_arm_q && !vm_b_pending_q && !vector_response_valid) begin
              vm_b_pending_q <= 1'b1;
              vm_b_paddr_q <= vm_b_arm_paddr_q;
            end
            if (VmLoadPrefetchB) begin
              if (vm_paddr[5:3] < 3'd6 && !vector_response_valid) begin
                vm_paddr <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd2, 3'b000};
                vm_b_arm_q <= vm_paddr[5:3] < 3'd5;
                vm_b_arm_paddr_q <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd3, 3'b000};
              end else begin
                vm_b_arm_q <= 1'b0;
                vm_state <= VM_IDLE;
              end
            end else if (vm_paddr[5:3] != 3'b111 && !vector_response_valid) begin
              vm_paddr <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd1, 3'b000};
              vm_b_arm_q <= 1'b0;
            end else begin
              vm_b_arm_q <= 1'b0;
              vm_state <= VM_IDLE;
            end
          end else begin
            if (!vector_response_valid) begin
              vm_pf_buf_valid_q <= 1'b1;
              vm_pf_buf_paddr_q <= vm_paddr;
              vm_pf_buf_data_q <= vm_load_data;
            end
            vm_b_arm_q <= 1'b0;
            vm_state <= VM_IDLE;
          end
        end
        VM_STORE:
        if (vm_posted_q) begin
          if (lsu_l1d.wready) begin
            if (vm_store_q_valid) begin
              vm_paddr <= vm_store_q_paddr;
              vm_posted_wdata_q <= vm_store_q_wdata;
              vm_store_q_valid <= 1'b0;
            end else if (vm_posted_store_ready && vector_mem_rsp_ready) begin
              vm_paddr <= vm_idle_paddr;
              vm_posted_wdata_q <= vector_mem_wdata;
            end else begin
              vm_posted_q <= 1'b0;
              vm_state <= VM_IDLE;
            end
          end else if (vm_posted_store_ready && vector_mem_rsp_ready) begin
            vm_store_q_valid <= 1'b1;
            vm_store_q_paddr <= vm_idle_paddr;
            vm_store_q_wdata <= vector_mem_wdata;
          end
        end else if (lsu_l1d.wready) begin
          vm_fault <= lsu_l1d.werr;
          vm_cause <= XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT);
          vm_skip <= vm_skip || rapt_pkg::addr_mmio(vm_paddr);
          if (!lsu_l1d.werr && vm_wide_split && !vm_high_word) vm_high_word <= 1'b1;
          else if (!lsu_l1d.werr && vm_unaligned && !vm_last_byte) begin
            vm_byte <= vm_byte + 1'b1;
            vm_state <= VM_CHECK;
          end else if (vm_direct_return && vector_mem_rsp_ready) begin
            vm_state <= VM_IDLE;
          end else begin
            if (lsu_l1d.werr) vm_tval <= vm_hmem_q ? vm_piece_tval : vm_beat_addr;
            vm_state <= VM_RESPONSE;
          end
        end
        VM_RESPONSE: if (vm_hmem_q ? hmem_wait_ack : vector_mem_rsp_ready) vm_state <= VM_IDLE;
        default: vm_state <= VM_IDLE;
      endcase
      if (vm_store_checked) begin
        vm_paddr <= vm_checked_pa;
        vm_pbmt <= vm_checked_pbmt;
        vm_nonidempotent <= vm_store_device;
        if (vm_store_failed || vm_store_split_device || vm_hmem_nc_misaligned_store) begin
          vm_fault <= 1'b1;
          vm_cause <= (vm_store_failed || vm_store_split_device)
              ? vm_store_cause : XLEN'(`RAPT_CAUSE_STORE_MISALIGNED);
          vm_tval <= vm_hmem_q ? vm_piece_tval
              : (vm_access_addr + XLEN'(vm_context.mmu_en || !vm_bare_fault
                  ? 4'd0 : vm_bare_fault_offset));
`ifdef RAPT_H_EXTENSION
          vm_gpaddr_q <= (vm_context.mmu_en && exu_l1d.trap) ? exu_l1d.gpaddr : '0;
          vm_gptw_q <= (vm_context.mmu_en && exu_l1d.trap) ? exu_l1d.gptw : 1'b0;
`endif
          vm_state <= VM_RESPONSE;
        end else if (vm_preflight) begin
          // Check each byte's translation and protection before the first
          // write. Resolve pieces again through the normal TLB when writing.
          vm_byte <= vm_last_byte ? '0 : vm_byte + 1'b1;
          vm_preflight <= !vm_last_byte;
          vm_state <= vm_last_byte && vm_probe ? VM_RESPONSE : VM_CHECK;
        end else vm_state <= vm_probe ? VM_RESPONSE : VM_STORE;
      end
    end
  end

  assign lsu_l1d.raddr = vm_active
      ? ((vm_read_physical_q || vm_state == VM_LOAD_PF) ? vm_paddr : vm_beat_addr)
      : scalar_l1d.raddr;
  always_comb begin
    lsu_l1d.rcontext = vm_active ? vm_context : scalar_l1d.rcontext;
    if (vm_active && (vm_read_physical_q || vm_state == VM_LOAD_PF)) lsu_l1d.rcontext.mmu_en = 0;
  end
  assign lsu_l1d.ralu = vm_active
      ? (vm_state == VM_LOAD_PF ? `RAPT_ALU_LD__ : vm_wide_split ? `RAPT_ALU_LW__ : vm_load_alu)
      : scalar_l1d.ralu;
  assign lsu_l1d.rvalid = vm_active
      ? (vm_state == VM_LOAD_CHECK || vm_state == VM_LOAD || vm_state == VM_LOAD_PF)
      : scalar_l1d.rvalid;
  assign lsu_l1d.rprobe = vm_active
      ? (vm_state != VM_LOAD_PF && (vm_probe || vm_state == VM_LOAD_CHECK))
      : scalar_l1d.rprobe;
  assign lsu_l1d.rmisaligned = vm_active ? vm_unaligned : scalar_l1d.rmisaligned;
  assign lsu_l1d.rcheck_valid = vm_active ? vm_wide_split : scalar_l1d.rcheck_valid;
  assign lsu_l1d.rcheck_offset = vm_active ? '0 : scalar_l1d.rcheck_offset;
  assign lsu_l1d.rcheck_size_m1 = vm_active
      ? (vm_state == VM_LOAD_CHECK ? 4'd7 : 4'd3) : scalar_l1d.rcheck_size_m1;
  assign lsu_l1d.rorig_size_m1 = vm_active ? vm_size_m1 : scalar_l1d.rorig_size_m1;
  assign lsu_l1d.atomic_lock = vm_active ? 1'b0 : scalar_l1d.atomic_lock;
  assign lsu_l1d.ordered = vm_active ? 1'b1 : scalar_l1d.ordered;
  assign lsu_l1d.rpc_hash = vm_active ? 12'd0 : scalar_l1d.rpc_hash;
  assign lsu_l1d.replay_allowed = vm_active ? 1'b0 : scalar_l1d.replay_allowed;
`ifdef RAPT_H_EXTENSION
  assign lsu_l1d.rguest = vm_active ? vm_guest_q : scalar_l1d.rguest;
  assign lsu_l1d.rexec = vm_active ? vm_exec_q : scalar_l1d.rexec;
  assign scalar_l1d.rpbmt = lsu_l1d.rpbmt;
  assign scalar_l1d.gpaddr = lsu_l1d.gpaddr;
  assign scalar_l1d.gptw = lsu_l1d.gptw;
`endif
  assign lsu_l1d.raddr_b = vm_active ? vm_b_addr : scalar_l1d.raddr_b;
  assign lsu_l1d.rcontext_b = vm_active ? '0 : scalar_l1d.rcontext_b;
  assign lsu_l1d.ralu_b = vm_active ? `RAPT_ALU_LD__ : scalar_l1d.ralu_b;
  assign lsu_l1d.rvalid_b = vm_active ? vm_b_valid : scalar_l1d.rvalid_b;
  assign lsu_l1d.waddr = vm_active
      ? vm_paddr + XLEN'(vm_wide_split && vm_high_word ? 4 : 0) : scalar_l1d.waddr;
  assign lsu_l1d.wpbmt = vm_active ? vm_pbmt : scalar_l1d.wpbmt;
  assign lsu_l1d.walu = vm_active ? (vm_wide_split ? 8'h0f : vm_strobe) : scalar_l1d.walu;
  assign lsu_l1d.wzero = vm_active ? 1'b0 : scalar_l1d.wzero;
  assign lsu_l1d.wvalid = vm_active ? vm_state == VM_STORE : scalar_l1d.wvalid;
  assign lsu_l1d.wdata = vm_active ? XLEN'(vm_store_data) : scalar_l1d.wdata;
  assign lsu_l1d.wmore = vm_active ? 1'b0 : scalar_l1d.wmore;
  assign lsu_l1d.wprecise = vm_active ? 1'b1 : scalar_l1d.wprecise;

  assign scalar_l1d.idle = !vm_active && lsu_l1d.idle;
  assign scalar_l1d.rdata = lsu_l1d.rdata;
  assign scalar_l1d.trap = !vm_active && lsu_l1d.trap;
  assign scalar_l1d.cause = lsu_l1d.cause;
  assign scalar_l1d.difftest_skip = lsu_l1d.difftest_skip;
  assign scalar_l1d.rready = !vm_active && lsu_l1d.rready;
  assign scalar_l1d.rretry = !vm_active && lsu_l1d.rretry;
  assign scalar_l1d.rmiss = !vm_active && lsu_l1d.rmiss;
  assign scalar_l1d.miss_wake = lsu_l1d.miss_wake;
  assign scalar_l1d.rdata_b = lsu_l1d.rdata_b;
  assign scalar_l1d.rready_b = !vm_active && lsu_l1d.rready_b;
  assign scalar_l1d.rretry_b = !vm_active && lsu_l1d.rretry_b;
  assign scalar_l1d.wready = !vm_active && lsu_l1d.wready;
  assign scalar_l1d.werr = !vm_active && lsu_l1d.werr;
  assign scalar_l1d.rnonidempotent = lsu_l1d.rnonidempotent;

  assign exu_l1d.mmu_en = vm_active ? vm_state == VM_TRANSLATE : scalar_mmu.mmu_en;
  assign exu_l1d.mem_context = vm_active ? vm_context : scalar_mmu.mem_context;
  assign exu_l1d.vaddr = vm_active ? vm_access_addr : scalar_mmu.vaddr;
  assign exu_l1d.walu = vm_active ? vm_store_alu : scalar_mmu.walu;
  assign exu_l1d.cmo_mgmt = vm_active ? !vm_write : scalar_mmu.cmo_mgmt;
  assign exu_l1d.valid = vm_active ? vm_state == VM_TRANSLATE : scalar_mmu.valid;
  assign exu_l1d.misaligned = vm_active ? vm_unaligned : scalar_mmu.misaligned;
  assign exu_l1d.reservation_clear = !vm_active && scalar_mmu.reservation_clear;
  assign exu_l1d.atomic_lock_req = scalar_mmu.atomic_lock_req;
`ifdef RAPT_H_EXTENSION
  assign exu_l1d.guest = vm_active ? vm_guest_q : scalar_mmu.guest;
  assign scalar_mmu.gpaddr = exu_l1d.gpaddr;
  assign scalar_mmu.gptw = exu_l1d.gptw;
`endif
  assign scalar_mmu.paddr = exu_l1d.paddr;
  assign scalar_mmu.pbmt = exu_l1d.pbmt;
  assign scalar_mmu.trap = !vm_active && exu_l1d.trap;
  assign scalar_mmu.cause = exu_l1d.cause;
  assign scalar_mmu.reservation = exu_l1d.reservation;
  assign scalar_mmu.reservation_valid = exu_l1d.reservation_valid;
  assign scalar_mmu.reservation_size_m1 = exu_l1d.reservation_size_m1;
  assign scalar_mmu.reservation_blocked = exu_l1d.reservation_blocked;
  assign scalar_mmu.atomic_lock_stall = vm_active || exu_l1d.atomic_lock_stall;
  assign scalar_mmu.ready = !vm_active && exu_l1d.ready;

  `RAPT_SVA_IMPLY(
      clock, reset, VECTOR_MEMORY_EXCLUSIVE, vm_active,
      !scalar_l1d.rvalid && !scalar_l1d.rvalid_b && !scalar_l1d.wvalid && !scalar_mmu.valid)
`ifdef RAPT_SVA_ACTIVE
  logic sva_vm_desc_live, sva_vm_desc_matches;
  assign sva_vm_desc_live = vm_state != VM_IDLE && vm_state != VM_LOAD_PF
      && !vm_posted_q && !(cmu_bcast.flush_pipe && vm_hmem_q);
  assign sva_vm_desc_matches = vm_probe == (!vm_hmem_q && vector_mem_probe)
      && vm_write == (vm_hmem_q ? hmem_write : vector_mem_write)
      && vm_size == (vm_hmem_q ? hmem_size : vector_mem_size);
  `RAPT_SVA_IMPLY(clock, reset, VM_BRIDGE_DESC_HELD, sva_vm_desc_live, sva_vm_desc_matches)
`endif
`ifdef RAPT_V_EXTENSION
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_MEMORY_RESPONSE_MATCH, vector_mem_rsp_valid,
                  !vector_mem_response_dropped)

  `RAPT_SVA_IMPLY(clock, reset, VECTOR_SCALAR_DEST,
                  vector_response_valid && !vector_trap && !vector_fp_write,
                  vector_rd == vector_response_metadata.rd)
  `RAPT_SVA_IMPLY(clock, reset, VECTOR_NO_AUTHORIZED_KILL, 1'b1, !vector_kill_blocked)
`endif
`else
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
  if (!rapt_pkg::PmaRegionsValid) begin : g_invalid_pma_regions
    $error("Invalid PMA regions: bounds, alignment, overlap or mapped attributes");
  end
  // Guards are independent per producer; candidate order carries no priority.
  // Validate each physical producer before publishing data or ROB control.
  rapt_pkg::completion_t completion_candidate[rapt_pkg::CompletionPorts];
  logic completion_candidate_identity_match[rapt_pkg::CompletionPorts];
  logic completion_candidate_payload_match[rapt_pkg::CompletionPorts];
  rob_completion_owner_if completion_owner ();
  for (genvar p = 0; p < IntegerIssuePorts; p++) begin : g_integer_candidate
    assign completion_candidate[p] = wb_integer_raw[p];
  end
  assign completion_candidate[FpuPort] = wb_fpu;
  assign completion_candidate[BranchPort] = wb_branch;
  assign completion_candidate[MemoryPort] = exu_ioq_bcast;
  assign completion_candidate[MulPort] = exu_wb_mul;
  // Each producer has an independent expression so a branch-queue wake
  // cannot acquire a dependency on the branch packet it is producing.
  function automatic rapt_pkg::completion_t accepted_completion(input rapt_pkg::completion_t packet,
                                                                input logic accepted);
    rapt_pkg::completion_t result;
    result = packet;
    result.valid = packet.valid && accepted;
    // The producer carries ROB identity through execution. Bind its immutable
    // FP destination once, before the registered and local wake paths diverge.
    result.fp_prd = packet.fp_wen ? completion_owner.fp_prd[packet.dest] : '0;
    return result;
  endfunction

  for (
      genvar integer_port = 0; integer_port < IntegerIssuePorts; integer_port++
  ) begin : g_integer_accept
    assign completion_accepted[integer_port] = accepted_completion(
        wb_integer_raw[integer_port], completion_guard_accepted[integer_port]
    );
  end
  assign completion_accepted[BranchPort] = accepted_completion(
      wb_branch, completion_guard_accepted[BranchPort]
  );
  assign completion_accepted[MemoryPort] = accepted_completion(
      exu_ioq_bcast, completion_guard_accepted[MemoryPort]
  );
  assign completion_accepted[MulPort] = accepted_completion(
      exu_wb_mul, completion_guard_accepted[MulPort]
  );
  assign completion_accepted[FpuPort] = accepted_completion(
      wb_fpu, completion_guard_accepted[FpuPort]
  );

  // Dedicated external wake view: no branch producer is on this input.
  rapt_pkg::completion_t branch_wake [rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t memory_wake;
  // Keep the memory-only wake writer independent of the other CDB slots.
  // Match the main operand bus even at the dedicated IEU wake inputs.
  if (RegisteredOperandWakePorts[MemoryPort]) begin : g_registered_memory_wake
    assign memory_wake = completion[MemoryPort];
  end else begin : g_live_memory_wake
    always_comb begin
      memory_wake = exu_ioq_bcast;
      memory_wake.valid = exu_ioq_bcast.valid && completion_guard_accepted[MemoryPort];
    end
  end
  for (genvar p = 0; p < IntegerIssuePorts; p++) begin : g_branch_wake
    if (RegisteredOperandWakePorts[p]) begin : g_registered
      assign branch_wake[p] = completion[p];
    end else begin : g_live
      always_comb begin
        branch_wake[p] = wb_integer_raw[p];
        branch_wake[p].valid = wb_integer_raw[p].valid && completion_guard_accepted[p];
      end
    end
  end
  assign branch_wake[BranchPort] = '0;
  assign branch_wake[MemoryPort] = memory_wake;
  assign branch_wake[MulPort] = '0;
  assign branch_wake[FpuPort] = RegisteredOperandWakePorts[FpuPort]
      ? completion[FpuPort] : completion_accepted[FpuPort];

  // Register every accepted completion before ROB recovery and retirement.
  // Selected operand ports reuse this boundary; other producer ports retain
  // their accepted same-cycle wake latency.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion_stage
    wire stage_flush = cmu_bcast.flush_pipe
        || (recovery.fast_rewind && completion_accepted[p].valid
            &&
    `RAPT_ROB_YOUNGER(completion_accepted[p].dest, recovery.owner, recovery.head)
    );
    if (p == BranchPort) begin : g_branch
      rapt_pkg::branch_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_branch_completion(completion_accepted[p]);
      assign completion[p] = rapt_pkg::expand_branch_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::branch_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == MemoryPort) begin : g_lsu
      rapt_pkg::lsu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_lsu_completion(completion_accepted[p]);
      assign completion[p] = rapt_pkg::expand_lsu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::lsu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == MulPort) begin : g_mdu
      rapt_pkg::mdu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_mdu_completion(completion_accepted[p]);
      assign completion[p] = rapt_pkg::expand_mdu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::mdu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == FpuPort) begin : g_fpu
      rapt_pkg::fpu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_fpu_completion(completion_accepted[p]);
      assign completion[p] = rapt_pkg::expand_fpu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::fpu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == IntegerSystemPort) begin : g_system
`ifdef RAPT_BACKEND_VM_BRIDGE
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(completion_accepted[p]),
          .completion(completion[p])
      );
`else
      rapt_pkg::system_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_system_completion(completion_accepted[p]);
      assign completion[p] = rapt_pkg::expand_system_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::system_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
`endif
    end else begin : g_alu
      rapt_pkg::alu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_alu_completion(completion_accepted[p]);
      assign completion[p] = rapt_pkg::expand_alu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::alu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end
  end
  // The global wake edge is shared by operand storage and queue allocations.
  // Optional local capture only wakes residents; the registered copy covers
  // owner transfer when an allocation coincides with an early local result.
  rapt_pkg::completion_t operand_wake[rapt_pkg::CompletionPorts];
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_operand_wake
    assign operand_wake[p] = RegisteredOperandWakePorts[p] ? completion[p] : completion_accepted[p];
  end
  if (!(IntegerIssuePorts > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_core configuration");
  end
  if (!(IntegerSystemPort < IntegerIssuePorts)) begin : g_invalid_config_1
    $error("Invalid rapt_core configuration");
  end
  if (!(rapt_pkg::CompletionPorts == IntegerIssuePorts + rapt_pkg::CompletionFixedPorts)) begin : g_invalid_config_2
    $error("Invalid rapt_core configuration");
  end
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion_guard
    logic accepted, guard_accept;
    // The IOQ only loses owners to a precise flush, which also kills its
    // completion. Each owner completes once. The memory port therefore keeps
    // the ROB owner lookup off the load-to-wake path and checks the same
    // identity contract in verification.
    if (p == MemoryPort) begin : g_trusted
      assign accepted = completion_candidate[p].valid;
      `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, MEMORY_COMPLETION_OWNER_LIVE,
                      completion_candidate[p].valid, guard_accept)
    end else begin : g_guarded
      assign accepted = guard_accept;
    end
    assign completion_guard_accepted[p] = accepted;
    rapt_completion_guard #(
        .Entries(rapt_pkg::CoreConfig.rob_entries),
        .IndexBits(rapt_pkg::ROBIndexBits),
        .GenerationBits(rapt_pkg::CoreConfig.rob_generation_bits),
        .PhysBits(rapt_pkg::PLENPkg),
        .ArchBits(rapt_pkg::RLENPkg),
        .EnforcePayload(1'b0)
    ) guard (
        .candidate_valid(completion_candidate[p].valid),
        .candidate_index(completion_candidate[p].dest),
        .candidate_generation(completion_candidate[p].generation),
        .candidate_prd(completion_candidate[p].prd),
        .candidate_rd(completion_candidate[p].rd),
        .live(completion_owner.live),
        .executing(completion_owner.executing),
        .owner_generation(completion_owner.generation),
        .owner_prd(completion_owner.prd),
        .owner_rd(completion_owner.rd),
        .accept(guard_accept),
        .identity_match(completion_candidate_identity_match[p]),
        .payload_match(completion_candidate_payload_match[p])
    );
    // prd/rd are immutable typed-packet payload, not a second allocation
    // identity. Keep their end-to-end check in verification without placing
    // two wide owner-table muxes on every production completion endpoint.
    `RAPT_SVA_IMPLY(clock, reset, COMPLETION_PAYLOAD_CONSISTENT,
                    completion_candidate[p].valid && completion_candidate_identity_match[p],
                    completion_candidate_payload_match[p])
  end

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
    // The integrated memory drain already registers the complete ordering point.
    assign drain_completion = writeback_done;
  end else begin : g_live_drain
    // Standalone clients may provide live cache status. Capture that status and
    // SQ quiescence together, and discard it when its serialized owner leaves.
    always_ff @(posedge clock) begin
      drain_completion <= writeback_drain && writeback_done && rou_lsu.sq_empty;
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
      .debug        (debug),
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

  // Only ALQ/BRQ resident data registers receive these local integer/load/
  // branch-link/MUL/FPU copies. ROU, PRF, MUL/DIV and memory consumers keep
  // the global edge. Local capture cannot feed same-cycle selection or
  // dispatch readiness, so a BRQ may capture its own registered link result.
  rapt_pkg::completion_t local_integer_wake[rapt_pkg::CompletionPorts];
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_local_integer_wake
    localparam bit RegisteredCrossDomain = RegisteredOperandWakePorts[p]
        && (p == BranchPort || p == MulPort || p == FpuPort);
    localparam bit LocalPort = p < IntegerIssuePorts
        || (LocalMemoryWake && p == MemoryPort) || RegisteredCrossDomain;
    if (LocalIntegerWake && LocalPort) begin : g_live
      assign local_integer_wake[p] = completion_accepted[p];
    end else begin : g_none
      assign local_integer_wake[p] = '0;
    end
  end
  // Live FEU result for LSU resident FP store data.
  rapt_pkg::completion_t local_fp_wake[rapt_pkg::CompletionPorts];
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_local_fp_wake
    if (LocalFpWake && RegisteredOperandWakePorts[p] && p == FpuPort) begin : g_live
      assign local_fp_wake[p] = completion_accepted[p];
    end else begin : g_none
      assign local_fp_wake[p] = '0;
    end
  end
  // FPQ residents capture live FP, load, and integer producer completions so
  // FLD/FLW -> FADD/FMA and Int -> FCVT/FMV avoid an extra broadcast cycle.
  rapt_pkg::completion_t feu_local_wake[rapt_pkg::CompletionPorts];
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_feu_local_wake
    localparam bit FeLocalPort = p < IntegerIssuePorts || p == BranchPort
        || p == MulPort || p == FpuPort || (LocalMemoryWake && p == MemoryPort);
    if (LocalFpWake && RegisteredOperandWakePorts[p] && FeLocalPort) begin : g_live
      assign feu_local_wake[p] = completion_accepted[p];
    end else begin : g_none
      assign feu_local_wake[p] = '0;
    end
  end
  rapt_ieu #(
      .LocalIntegerWake(LocalIntegerWake),
      .TagOnly(TagOnlyBackend),
      .PreIssueVector(DirectDispatch)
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
      .vector_issue_ready(vector_command_ready),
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
      .store_error_i(!vm_active && lsu_l1d.wvalid && lsu_l1d.werr),
`else
      .store_error_i(lsu_l1d.wvalid && lsu_l1d.werr),
`endif
      .store_error_addr_i(lsu_l1d.waddr),
      .store_error_strb_i(lsu_l1d.walu),
`ifdef RAPT_V_EXTENSION
      .vector_dirty_i(retire_vset || (rou_cmu.slot[0].valid && retire_vector_dirty)),
      .vector_fp_dirty_i(rou_cmu.slot[0].valid && retire_vector_fp_dirty),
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
  assign empty_o = !(|completion_owner.live) && rnu_operand.empty && rou_rename_empty;
  assign sq_empty_o = rou_lsu.sq_empty;
endmodule
`undef RAPT_BACKEND_VM_BRIDGE
