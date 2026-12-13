`include "rapt.svh"

// Floating-point wake qualification, vector-move port sharing, and
// rename/commit/scalar port marshaling for rapt_fp_registers inside rapt_rou.
module rapt_rou_fp_ctrl #(
    parameter type UopT = rapt_pkg::uop_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned CommitWidth = rapt_pkg::CoreConfig.commit_width,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned IIQ_SIZE = rapt_pkg::CoreConfig.dispatch_entries,
    parameter int unsigned OperandSpillEntries = rapt_pkg::CoreConfig.operand_spill_entries,
    parameter int unsigned ActiveSteerCandidates =
        rapt_pkg::CoreConfig.steer_scan_entries - NumSlots,
    parameter int unsigned GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int unsigned CheckpointEntries = rapt_pkg::CoreConfig.branch_checkpoints,
    parameter logic [31:0] FpWritePorts = '1,
    parameter bit ShareVectorFpPort = 1'b0,
    parameter int unsigned VectorFpPort = rapt_pkg::CoreConfig.integer_system_port,
    parameter int unsigned ScalarFpPort = rapt_pkg::completion_fpu_port(rapt_pkg::CoreConfig),
    parameter bit CompactFpOperands = 1'b0,
    parameter bit SeparateOperandWake = 1'b0,
    parameter bit DirectDispatch = 1'b0,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned QBits = rapt_pkg::index_bits(IIQ_SIZE),
    parameter int unsigned SpillBits = rapt_pkg::index_bits(OperandSpillEntries),
    parameter int unsigned ActiveCandidateBits = rapt_pkg::index_bits(ActiveSteerCandidates),
    parameter int unsigned CheckpointBits = rapt_pkg::index_bits(CheckpointEntries),
    parameter int unsigned FpSourceBits =
        rapt_pkg::index_bits(CompactFpOperands ? OperandSpillEntries : ROB_SIZE)
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input logic clock,
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input CompletionT operand_wake[NumCompletions],
    input logic [QBits-1:0] deq_index[NumSlots],
    input UopT uoq_uops[IIQ_SIZE],
    input logic uoq_checkpoint_valid[IIQ_SIZE],
    input logic [CheckpointBits-1:0] uoq_checkpoint[IIQ_SIZE],
    input logic [RBits-1:0] rob_alloc[NumSlots],
    input logic [GenerationBits-1:0] rob_next_generation[ROB_SIZE],
    input logic [SpillBits-1:0] spill_allocate_index[NumSlots],
    input logic [SpillBits-1:0] spill_read_index_slot[NumSlots],
    input logic [RBits-1:0] active_dispatch_index[ActiveSteerCandidates],
    input logic [ActiveCandidateBits-1:0] active_slot[NumSlots],
    input rapt_pkg::fp_sources_t fp_alloc_source[NumSlots],
    input rapt_pkg::fp_sources_t fp_resident_source[NumSlots],
    input rapt_pkg::fp_sources_t fp_read_source,
    input logic [2:0] fp_disp_used[NumSlots],
    input logic [2:0][63:0] fp_value[NumSlots+1],
    input rapt_pkg::fp_wait_t [2:0] fp_wait[NumSlots+1],
    input logic commit_fire[CommitWidth],
    input logic [CommitWidth-1:0] head_trap_q,
    /* verilator lint_on UNUSEDSIGNAL */
    output CompletionT fp_file_wake[NumCompletions],
    output UopT fp_allocate_uop[NumSlots],
    output logic [GenerationBits-1:0] fp_allocate_generation[NumSlots],
    output logic [FpSourceBits-1:0] fp_source_write_index[NumSlots],
    output logic [FpSourceBits-1:0] fp_source_read_index[NumSlots],
    output rapt_pkg::fp_sources_t fp_source[NumSlots+1],
    output rapt_pkg::fp_sources_t fp_dispatch_source[NumSlots],
    output logic fp_checkpoint_valid[NumSlots],
    output logic [CheckpointBits-1:0] fp_checkpoint[NumSlots],
    output logic [2:0] fp_used[NumSlots+1],
    output logic [2:0][63:0] fp_disp_value[NumSlots],
    output rapt_pkg::fp_wait_t [2:0] fp_disp_wait[NumSlots],
    output logic fp_commit_valid[CommitWidth],
    output logic [2:0][63:0] operand_read_value,
    output logic [2:0] fp_read_ready,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic reset
    /* verilator lint_on UNUSEDSIGNAL */
);
  CompletionT fp_operand_wake[NumCompletions];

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
        ? FpSourceBits'(spill_read_index_slot[s])
        : FpSourceBits'(active_dispatch_index[active_slot[s]]);
    assign fp_source[s] = DirectDispatch ? fp_alloc_source[s] : fp_resident_source[s];
    assign fp_dispatch_source[s] = fp_source[s];
    assign fp_checkpoint_valid[s] = uoq_checkpoint_valid[deq_index[s]];
    assign fp_checkpoint[s] = uoq_checkpoint[deq_index[s]];
    assign fp_used[s] = fp_disp_used[s];
    assign fp_disp_value[s] = fp_value[s];
    assign fp_disp_wait[s] = fp_wait[s];
  end

  for (genvar c = 0; c < CommitWidth; c++) begin : g_fp_commit_ports
    assign fp_commit_valid[c] = commit_fire[c] && !head_trap_q[c];
  end

  assign fp_source[NumSlots] = fp_read_source;
  assign fp_used[NumSlots] = '1;
  assign operand_read_value = fp_value[NumSlots];
  for (genvar k = 0; k < 3; k++) begin : g_fp_read_ready
    assign fp_read_ready[k] = fp_wait[NumSlots][k] == '0;
  end
endmodule
