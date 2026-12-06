`include "rapt_if.svh"

// The FPGA queue reads the uop only after selection. Check its actual output
// against the current ROB head and VPU handshake across both write banks.
module formal_iq_vector_head (
    input logic clock,
    reset,
    enable,
    vpu_ready,
    input logic [1:0] offer,
    vector_op,
    input rapt_pkg::rob_index_t head,
    owner0,
    owner1
);
  import rapt_pkg::*;
  dispatch_slot_t dispatch[2];
  completion_t idle[CompletionPorts];
  issue_packet_t issue[1];
  dpu_iq_if #(
      .RS_SIZE(2),
      .Width(2)
  ) disp ();
  cmu_bcast_if cmu ();

  assign idle = '{default: '0};
  assign cmu.flush_pipe = 1'b0;
  for (genvar s = 0; s < 2; s++) begin : g_dispatch
    assign disp.rs_idx[s] = disp.free_idx[s];
    assign disp.accept[s] = !reset && offer[s] && disp.free_found[s];
    always_comb begin
      dispatch[s] = '0;
      dispatch[s].uop.schedule.issue_ports = 1;
      dispatch[s].uop.execute.vector = vector_op[s];
      dispatch[s].dest = s == 0 ? owner0 : owner1;
    end
  end

  rapt_iq #(
      .NumSlots(2),
      .IQ_SIZE(2),
      .HeadVectorIssue(1'b1)
  ) dut (
      .clock,
      .reset,
      .completion(idle),
      .local_operand_wake(idle),
      .combo_source(idle),
      .dispatch,
      .disp,
      .cmu_bcast(cmu),
      .cancel_valid(1'b0),
      .cancel_head(head),
      .cancel_owner('0),
      .issue_enable(enable),
      .resource_ready(vpu_ready),
      .issue,
      .occ_o(),
      .pmu_iq_full()
  );

  logic started = 1'b0;
  always_ff @(posedge clock) begin
    if (!started) assume (reset);
    started <= 1'b1;
    if (!reset && issue[0].valid) begin
      if (issue[0].uop.execute.vector) assert (issue[0].dest == head && vpu_ready);
      cover (issue[0].uop.execute.vector && dut.issue_data_index[0] == 1);
      cover (!issue[0].uop.execute.vector && issue[0].dest != head && !vpu_ready);
    end
  end
endmodule
