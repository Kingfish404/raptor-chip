`include "rapt.svh"

// Combinational per-entry ROB retirement-flag projection and next-state
// transition logic (reset/flush > fast rewind > retire > completion >
// endpoint acceptance > allocation > hold).
module rapt_rou_entry_flags #(
    parameter type RetireFlagsT = logic,
    parameter type WritebackFlagsT = logic,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned CommitWidth = rapt_pkg::CoreConfig.commit_width,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned ActiveSteerCandidates =
        rapt_pkg::CoreConfig.steer_scan_entries - NumSlots,
    parameter bit DirectDispatch = 1'b0,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned SlotBits = rapt_pkg::index_bits(NumSlots)
) (
    input logic flush_pipe,
    input logic fast_rewind_fire,
    input logic [RBits-1:0] recovery_owner,
    input logic [ROB_SIZE-1:0] rob_younger,
    /* verilator lint_off UNUSEDSIGNAL */
    input rapt_pkg::rob_entry_t rob_entry[ROB_SIZE],
    /* verilator lint_on UNUSEDSIGNAL */
    input logic rob_control_flow[ROB_SIZE],
    input logic rob_ras_op[ROB_SIZE],
    input logic rob_serializing[ROB_SIZE],
    input logic [ROB_SIZE-1:0] rob_bpu_mispredict,
    input logic rob_atomic[ROB_SIZE],
    input logic rob_drains_sq[ROB_SIZE],
    input logic rob_fence_time[ROB_SIZE],
    input logic rob_cbo[ROB_SIZE],
    input logic rob_cbo_inval[ROB_SIZE],
    input logic rob_fence_i_kind[ROB_SIZE],
    input RetireFlagsT allocation_flags[NumSlots],
    input logic [ROB_SIZE-1:0] entry_allocate_hit,
    input logic [SlotBits-1:0] entry_allocate_lane[ROB_SIZE],
    input logic [ROB_SIZE-1:0] entry_complete_hit,
    /* verilator lint_off UNUSEDSIGNAL */
    input CompletionT completion[NumCompletions],
    input WritebackFlagsT port_flags[NumCompletions],
    input logic active_endpoint_fire[ActiveSteerCandidates],
    input logic [RBits-1:0] active_dispatch_index[ActiveSteerCandidates],
    /* verilator lint_on UNUSEDSIGNAL */
    input logic commit_fire[CommitWidth],
    input logic [RBits-1:0] commit_index[CommitWidth],
    output WritebackFlagsT entry_wb[ROB_SIZE],
    output RetireFlagsT registered_flags[ROB_SIZE],
    output RetireFlagsT entry_next_flags[ROB_SIZE],
    input logic reset
);
  for (genvar entry = 0; entry < ROB_SIZE; entry++) begin : g_entry
    always_comb begin
      entry_wb[entry] = '0;
      for (int p = 0; p < NumCompletions; p++)
      if (int'(completion[p].dest) == entry) entry_wb[entry] |= port_flags[p];
    end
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
    always_comb begin
      entry_next_flags[entry] = entry_allocate_hit[entry]
          ? allocation_flags[entry_allocate_lane[entry]] : registered_flags[entry];
      if (!DirectDispatch) begin
        for (int s = 0; s < ActiveSteerCandidates; s++)
        if (active_endpoint_fire[s] && int'(active_dispatch_index[s]) == entry)
          entry_next_flags[entry].state = rapt_pkg::ROB_EX;
      end
      if (entry_wb[entry].updates.control_flow) begin
        entry_next_flags[entry].mispredict = entry_wb[entry].mispredict;
        entry_next_flags[entry].bpu_mispredict = entry_wb[entry].mispredict;
      end
      if (entry_wb[entry].updates.memory) entry_next_flags[entry].wen = entry_wb[entry].wen;
      if (entry_wb[entry].updates.exception) entry_next_flags[entry].trap = entry_wb[entry].trap;
      if (entry_complete_hit[entry]) entry_next_flags[entry].state = rapt_pkg::ROB_WB;
      for (int c = 0; c < CommitWidth; c++)
      if (commit_fire[c] && int'(commit_index[c]) == entry) begin
        entry_next_flags[entry].state = rapt_pkg::ROB_CM;
        entry_next_flags[entry].trap = 1'b0;
        entry_next_flags[entry].wen = 1'b0;
        entry_next_flags[entry].bpu_mispredict = 1'b0;
      end
      if (fast_rewind_fire && entry == int'(recovery_owner))
        entry_next_flags[entry].mispredict = 1'b0;
      if (fast_rewind_fire && rob_younger[entry]) begin
        entry_next_flags[entry].state = rapt_pkg::ROB_CM;
        entry_next_flags[entry].trap = 1'b0;
        entry_next_flags[entry].wen = 1'b0;
        entry_next_flags[entry].mispredict = 1'b0;
        entry_next_flags[entry].bpu_mispredict = 1'b0;
      end
      if (reset || flush_pipe) begin
        entry_next_flags[entry].state = rapt_pkg::ROB_CM;
        entry_next_flags[entry].bpu_mispredict = 1'b0;
      end
`ifndef SYNTHESIS
      if (entry_complete_hit[entry]) entry_next_flags[entry].difftest_skip = entry_wb[entry].skip;
`endif
    end
  end
endmodule
