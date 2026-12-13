`include "rapt.svh"

// ROB allocation admission, slot payload assembly, per-entry generation
// counters, next-PC calculation, and checkpoint prediction index routing.
module rapt_rou_alloc #(
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter type UopT = rapt_pkg::uop_t,
    parameter type RetireFlagsT = logic,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned RenameWidth = rapt_pkg::CoreConfig.rename_width,
    parameter int unsigned SteerCandidates = rapt_pkg::CoreConfig.steer_scan_entries,
    parameter int unsigned IIQ_SIZE = rapt_pkg::CoreConfig.dispatch_entries,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned NumDependencies = rapt_pkg::CoreConfig.completion_dependencies,
    parameter int unsigned PLEN = rapt_pkg::index_bits(rapt_pkg::CoreConfig.phys_regs),
    parameter int unsigned GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int unsigned CheckpointEntries = rapt_pkg::CoreConfig.branch_checkpoints,
    parameter int unsigned XLEN = rapt_pkg::CoreConfig.xlen,
    parameter int unsigned PcW = `RAPT_PC_BITS_OF(XLEN),
    parameter bit DirectRenameInput = 1'b0,
    parameter bit DirectDispatch = 1'b0,
    parameter bit EarlyBranchRecovery = 1'b0,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned QBits = rapt_pkg::index_bits(IIQ_SIZE),
    parameter int unsigned CheckpointBits = rapt_pkg::index_bits(CheckpointEntries),
    parameter int unsigned PredictionReads = NumCompletions + NumSlots + int'(EarlyBranchRecovery)
) (
    input logic clock,
    input logic flush_pipe,
    input logic debug_halt,
    input logic serialize_in_flight,
    input logic rob_empty,
    input logic recovery_pending,
    input logic [RBits-1:0] rob_tail,
    input logic [ROB_SIZE-1:0] rob_entry_busy,
    input logic [IIQ_SIZE-1:0] uoq_valid,
    input UopT uoq_uops[IIQ_SIZE],
    input logic [PLEN-1:0] uoq_pr1[IIQ_SIZE],
    input logic [PLEN-1:0] uoq_pr2[IIQ_SIZE],
    input logic [PLEN-1:0] uoq_prd[IIQ_SIZE],
    input logic [PLEN-1:0] uoq_prs[IIQ_SIZE],
    input logic [XLEN-1:0] uoq_op1[IIQ_SIZE],
    input logic [XLEN-1:0] uoq_op2[IIQ_SIZE],
    input logic uoq_checkpoint_valid[IIQ_SIZE],
    input logic [CheckpointBits-1:0] uoq_checkpoint[IIQ_SIZE],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [PcW-1:1] pred_write_pnpc[RenameWidth],
    input RetireFlagsT allocation_flags[NumSlots],
    input logic fp_allocate_ready[NumSlots],
    input logic spill_allocate_ready[NumSlots],
    input logic candidate_ready[SteerCandidates],
    input logic [CheckpointBits-1:0] prediction_index_cf[NumCompletions],
    input logic [CheckpointBits-1:0] prediction_index_early,
    input logic [PcW-1:0] prediction[PredictionReads],
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [CheckpointBits-1:0] prediction_index[PredictionReads],
    output logic [PcW-1:0] prediction_cf[NumCompletions],
    output logic [PcW-1:0] prediction_early,
    output logic [QBits-1:0] deq_index[NumSlots],
    output logic [RBits-1:0] rob_alloc[NumSlots],
    output logic [GenerationBits-1:0] rob_next_generation[ROB_SIZE],
    output logic admission_present[NumSlots],
    output logic admission_rob_available[NumSlots],
    output logic admission_serial[NumSlots],
    output logic admission_eligible[NumSlots],
    output logic allocation_zero_elim[NumSlots],
    output logic deq_fire[NumSlots],
    output int unsigned dispatch_count,
    output rapt_pkg::dispatch_stop_t dispatch_stop,
    output SlotT allocation[NumSlots],
    output logic [PcW-1:0] alloc_next_pc[NumSlots],
    input logic reset
);
  logic allocation_endpoint_ready[NumSlots];

  rapt_dispatch_admit #(
      .Width(NumSlots)
  ) admission (
      .reset,
      .flush(flush_pipe),
      .halt(debug_halt),
      .serial_in_flight(serialize_in_flight),
      .rob_empty(rob_empty),
      .recovery_pending,
      .present(admission_present),
      .rob_available(admission_rob_available),
      .serial(admission_serial),
      .endpoint_ready(allocation_endpoint_ready),
      .eligible(admission_eligible),
      .accepted(deq_fire),
      .count(dispatch_count),
      .stop_reason(dispatch_stop)
  );

  for (genvar p = 0; p < NumCompletions; p++) begin : g_pred_cf_map
    assign prediction_index[p] = prediction_index_cf[p];
    assign prediction_cf[p] = prediction[p];
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_prediction_index
    assign prediction_index[NumCompletions+s] = uoq_checkpoint[deq_index[s]];
  end
  if (EarlyBranchRecovery) begin : g_pred_early_map
    assign prediction_index[NumCompletions+NumSlots] = prediction_index_early;
    assign prediction_early = prediction[NumCompletions+NumSlots];
  end else begin : g_no_pred_early_map
    assign prediction_early = '0;
  end

  for (genvar entry = 0; entry < ROB_SIZE; entry++) begin : g_generation
    always_ff @(posedge clock) begin
      if (reset) rob_next_generation[entry] <= '0;
      else begin
        for (int s = 0; s < NumSlots; s++)
        if (deq_fire[s] && int'(rob_alloc[s]) == entry)
          rob_next_generation[entry] <= rob_next_generation[entry] + 1'b1;
      end
    end
  end

  for (genvar s = 0; s < NumSlots; s++) begin : g_allocation_payload
    wire [QBits-1:0] source_index = deq_index[s];
    assign deq_index[s] = QBits'(s);
    assign rob_alloc[s] = RBits'((int'(rob_tail) + s) % ROB_SIZE);
    assign admission_present[s] = uoq_valid[source_index];
    assign admission_rob_available[s] = !rob_entry_busy[rob_alloc[s]] && fp_allocate_ready[s];
    assign admission_serial[s] = allocation_flags[s].serializing;
    assign allocation_zero_elim[s] = uoq_uops[source_index].execute.int_op.zero_idiom
        && uoq_uops[source_index].rd != '0 && uoq_prd[source_index] == '0
        && !uoq_uops[source_index].trap && !uoq_uops[source_index].execute.sys.valid;
    assign allocation_endpoint_ready[s] = allocation_zero_elim[s]
        || (DirectDispatch ? candidate_ready[s] : spill_allocate_ready[s]);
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
      for (int d = 0; d < NumDependencies; d++) begin
        allocation[s].dep_valid[d] = 1'b0;
        allocation[s].dep_tag[d] = '0;
        allocation[s].dep_generation[d] = '0;
      end
      if (allocation[s].uop.execute.branch.jump && !allocation[s].uop.execute.branch.indirect)
        alloc_next_pc[s] = allocation[s].uop.pc + PcW'($signed(allocation[s].uop.imm));
      else if (uoq_checkpoint_valid[source_index] && allocation_flags[s].control_flow) begin
        if (DirectRenameInput && RenameWidth == NumSlots)
          alloc_next_pc[s] = {pred_write_pnpc[s], 1'b0};
        else alloc_next_pc[s] = {prediction[NumCompletions+s][PcW-1:1], 1'b0};
      end else begin
        alloc_next_pc[s] = allocation[s].uop.pc + (allocation[s].uop.c ? PcW'(2) : PcW'(4));
      end
    end
  end
endmodule
