`include "rapt.svh"
`include "rapt_if.svh"

// Transparent functional boundary, including load-fast confirmation and
// writeback backpressure. XLEN and payload types follow the selected preset.
module rapt_feu_syn_top #(
    parameter int unsigned NumSlots = rapt_pkg::DispatchWidth,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned FPQ_SIZE = rapt_pkg::CoreConfig.iq_entries
) (
    input logic [1:0][rapt_pkg::PLENPkg-1:0] int_source_regs[NumSlots],
    input rapt_pkg::fp_sources_t fp_dispatch_source[NumSlots],
    output rapt_pkg::fp_sources_t fp_read_source,
    input logic [2:0][63:0] operand_read_value,
    input logic [2:0] fp_read_ready,
    output logic [rapt_pkg::PLENPkg-1:0] int_operand_address,
    input logic [`RAPT_XLEN-1:0] int_operand_value,
    input logic int_operand_valid,
    input logic clock,
    reset,
    cancel_valid,
    input logic [$clog2(rapt_pkg::CoreConfig.rob_entries)-1:0] cancel_head,
    cancel_owner,
    input rapt_pkg::dispatch_slot_t dispatch[NumSlots],
    input rapt_pkg::completion_t completion[NumCompletions],
    input rapt_pkg::completion_t early_completion[NumCompletions],
    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    input logic fpq_accept[NumSlots],
    input logic [rapt_pkg::index_bits(FPQ_SIZE)-1:0] fpq_index[NumSlots],
    output logic fpq_free[NumSlots],
    output logic [rapt_pkg::index_bits(FPQ_SIZE)-1:0] fpq_free_index[NumSlots],
    output rapt_pkg::completion_t wb_fpu,
    input logic wb_accept,
    output logic issue_enable
);
  rapt_pkg::completion_t local_fp_wake[NumCompletions];
  for (genvar p = 0; p < NumCompletions; p++) begin : g_local_fp_wake
    assign local_fp_wake[p] = '0;
  end
  dpu_iq_if #(
      .RS_SIZE(FPQ_SIZE),
      .Width(NumSlots)
  ) disp_fpq ();
  for (genvar s = 0; s < NumSlots; s++) begin : g_slot
    assign disp_fpq.accept[s] = fpq_accept[s];
    assign disp_fpq.rs_idx[s] = fpq_index[s];
    assign fpq_free[s] = disp_fpq.free_found[s];
    assign fpq_free_index[s] = disp_fpq.free_idx[s];
  end
  rapt_feu #(
      .NumSlots(NumSlots),
      .NumCompletions(NumCompletions),
      .FPQ_SIZE(FPQ_SIZE)
  ) dut (
      .early_completion,
      .int_source_regs,
      .fp_dispatch_source,
      .fp_read_source,
      .operand_read_value,
      .fp_read_ready,
      .int_operand_address,
      .int_operand_value,
      .int_operand_valid,
      .clock,
      .reset,
      .cancel_valid,
      .cancel_head,
      .cancel_owner,
      .dispatch,
      .completion,
      .cmu_bcast,
      .csr_bcast,
      .disp_fpq,
      .wb_fpu,
      .wb_accept,
      .issue_enable,
      .local_fp_wake(local_fp_wake),
      .completion_ready(1'b1)
  );
endmodule
