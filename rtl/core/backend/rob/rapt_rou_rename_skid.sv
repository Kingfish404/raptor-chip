`include "rapt.svh"

// Rename-to-dispatch skid buffer / direct input adapter for the ROU.
// Holds one registered rename group to absorb ROB allocation backpressure, or
// forwards a registered equal-width rename stream directly when DirectRenameInput
// is enabled.
module rapt_rou_rename_skid #(
    parameter type UopT = rapt_pkg::uop_t,
    parameter int unsigned RenameWidth = rapt_pkg::CoreConfig.rename_width,
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned IIQ_SIZE = rapt_pkg::CoreConfig.dispatch_entries,
    parameter int unsigned XLEN = rapt_pkg::CoreConfig.xlen,
    parameter int unsigned PLEN = rapt_pkg::index_bits(rapt_pkg::CoreConfig.phys_regs),
    parameter int unsigned CheckpointBits =
        rapt_pkg::index_bits(rapt_pkg::CoreConfig.branch_checkpoints),
    parameter bit DirectRenameInput = 1'b0,
    parameter int unsigned SkidCountBits = rapt_pkg::index_bits(RenameWidth + 1)
) (
    input logic clock,
    input logic flush_pipe,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic debug_step,
    input logic debug_step_issued_q,
    input logic recovery_pending,
    /* verilator lint_on UNUSEDSIGNAL */
    input int unsigned enqueue_count,
    input logic deq_fire[NumSlots],
    input int unsigned dispatch_count,
    input logic rnu_valid[RenameWidth],
    input UopT rnu_uop[RenameWidth],
    input rapt_pkg::tage_meta_t rnu_tage_meta[RenameWidth],
    input logic [PLEN-1:0] rnu_pr1[RenameWidth],
    input logic [PLEN-1:0] rnu_pr2[RenameWidth],
    input logic [PLEN-1:0] rnu_prd[RenameWidth],
    input logic [PLEN-1:0] rnu_prs[RenameWidth],
    input logic [XLEN-1:0] rnu_op1[RenameWidth],
    input logic [XLEN-1:0] rnu_op2[RenameWidth],
    input logic rnu_checkpoint_valid[RenameWidth],
    input logic [CheckpointBits-1:0] rnu_checkpoint[RenameWidth],
    output logic skid_replace,
    output logic skid_empty,
    output logic [SkidCountBits-1:0] skid_count,
    output logic [SkidCountBits-1:0] skid_start,
    output logic [IIQ_SIZE-1:0] uoq_valid,
    output UopT uoq_uops[IIQ_SIZE],
    output rapt_pkg::tage_meta_t uoq_tage_meta[IIQ_SIZE],
    output logic [PLEN-1:0] uoq_pr1[IIQ_SIZE],
    output logic [PLEN-1:0] uoq_pr2[IIQ_SIZE],
    output logic [PLEN-1:0] uoq_prd[IIQ_SIZE],
    output logic [PLEN-1:0] uoq_prs[IIQ_SIZE],
    output logic [XLEN-1:0] uoq_op1[IIQ_SIZE],
    output logic [XLEN-1:0] uoq_op2[IIQ_SIZE],
    output logic uoq_checkpoint_valid[IIQ_SIZE],
    output logic [CheckpointBits-1:0] uoq_checkpoint[IIQ_SIZE],
    input logic reset
);
  localparam int SkidIndexBits = rapt_pkg::index_bits(RenameWidth);

  if (!(RenameWidth > 0 && IIQ_SIZE >= RenameWidth && IIQ_SIZE >= NumSlots)) begin : g_invalid_cfg
    $error("Invalid rapt_rou_rename_skid configuration");
  end

  function automatic UopT without_prediction(input UopT u);
    UopT result;
    result = u;
    result.execute.branch.predicted_taken = 1'b0;
    return result;
  endfunction

  logic [SkidCountBits-1:0] skid_count_next;
  // Registered prefix validity keeps count decoding off the allocation edge.
  logic [RenameWidth-1:0] skid_valid;
  logic [RenameWidth-1:0] skid_remaining;
  for (genvar s = 0; s < RenameWidth; s++) begin : g_skid_remaining
    if (s < NumSlots) begin : g_slot
      assign skid_remaining[s] = skid_valid[s] && !deq_fire[s];
    end else begin : g_tail
      assign skid_remaining[s] = skid_valid[s];
    end
  end
  assign skid_replace = !(|skid_remaining);
  assign skid_empty = DirectRenameInput ? !rnu_valid[0] : !skid_valid[0];
  if (!DirectRenameInput) begin : g_skid_replace_contract
    `RAPT_SVA(clock, reset, ROU_SKID_REPLACE, skid_replace == (dispatch_count == int'(skid_count)))
  end

  assign skid_count_next = DirectRenameInput
      ? '0 : SkidCountBits'(int'(skid_count) - dispatch_count + enqueue_count);
  always_ff @(posedge clock) begin
    if (reset || flush_pipe) begin
      skid_count <= '0;
      skid_start <= '0;
      skid_valid <= '0;
    end else if (!DirectRenameInput) begin
      skid_count <= skid_count_next;
      for (int s = 0; s < RenameWidth; s++) skid_valid[s] <= int'(skid_count_next) > s;
      if (skid_replace) begin
        skid_start <= '0;
      end else begin
        skid_start <= SkidCountBits'(int'(skid_start) + dispatch_count);
      end
    end
  end

  UopT skid_uop[RenameWidth];
  rapt_pkg::tage_meta_t skid_tage_meta[RenameWidth];
  logic [PLEN-1:0] skid_pr1[RenameWidth], skid_pr2[RenameWidth];
  logic [PLEN-1:0] skid_prd[RenameWidth], skid_prs[RenameWidth];
  logic [XLEN-1:0] skid_op1[RenameWidth], skid_op2[RenameWidth];
  logic skid_checkpoint_valid[RenameWidth];
  logic [CheckpointBits-1:0] skid_checkpoint[RenameWidth];

  // Capture a group when empty or after complete allocation unless
  // DirectRenameInput feeds the registered rename_pipe directly.
  if (DirectRenameInput && RenameWidth == NumSlots) begin : g_direct_input
    for (genvar s = 0; s < RenameWidth; s++) begin : g_unused_skid
      assign skid_uop[s] = '0;
      assign skid_tage_meta[s] = '0;
      assign skid_pr1[s] = '0;
      assign skid_pr2[s] = '0;
      assign skid_prd[s] = '0;
      assign skid_prs[s] = '0;
      assign skid_op1[s] = '0;
      assign skid_op2[s] = '0;
      assign skid_checkpoint_valid[s] = 1'b0;
      assign skid_checkpoint[s] = '0;
    end
    for (genvar s = 0; s < IIQ_SIZE; s++) begin : g_allocation_input
      if (s < RenameWidth) begin : g_lane
        assign uoq_valid[s] = rnu_valid[s] && !debug_step_issued_q && (s == 0 || !debug_step);
        assign uoq_uops[s] = without_prediction(rnu_uop[s]);
        assign uoq_tage_meta[s] = rnu_tage_meta[s];
        assign uoq_pr1[s] = rnu_pr1[s];
        assign uoq_pr2[s] = rnu_pr2[s];
        assign uoq_prd[s] = rnu_prd[s];
        assign uoq_prs[s] = rnu_prs[s];
        assign uoq_op1[s] = rnu_op1[s];
        assign uoq_op2[s] = rnu_op2[s];
        assign uoq_checkpoint_valid[s] = rnu_checkpoint_valid[s];
        assign uoq_checkpoint[s] = rnu_checkpoint[s];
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
          skid_uop[s] <= without_prediction(rnu_uop[s]);
          skid_tage_meta[s] <= rnu_tage_meta[s];
          skid_pr1[s] <= rnu_pr1[s];
          skid_pr2[s] <= rnu_pr2[s];
          skid_prd[s] <= rnu_prd[s];
          skid_prs[s] <= rnu_prs[s];
          skid_op1[s] <= rnu_op1[s];
          skid_op2[s] <= rnu_op2[s];
          skid_checkpoint_valid[s] <= rnu_checkpoint_valid[s];
          skid_checkpoint[s] <= rnu_checkpoint[s];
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
        assign uoq_uops[s] = without_prediction(skid_uop[held_index]);
        assign uoq_tage_meta[s] = skid_tage_meta[held_index];
        assign uoq_pr1[s] = skid_pr1[held_index];
        assign uoq_pr2[s] = skid_pr2[held_index];
        assign uoq_prd[s] = skid_prd[held_index];
        assign uoq_prs[s] = skid_prs[held_index];
        assign uoq_op1[s] = skid_op1[held_index];
        assign uoq_op2[s] = skid_op2[held_index];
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
endmodule
