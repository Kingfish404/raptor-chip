`include "rapt.svh"

// Store-Set Lite Memory Dependence Predictor (MDP) & speculative-load tracker.
//
// When StoreSetEntries > 0, younger cacheable loads predicted independent may
// issue to L1D past older unresolved plain stores. Early broadcast remains
// gated until older stores resolve. Any resolved overlap invalidates the
// speculative load cleanly inside the IOQ (zero pipeline flush) and trains
// the PC-indexed saturating dependence table with periodic decay.
module rapt_lsu_store_set #(
    parameter int unsigned IOQ_SIZE        = 8,
    parameter int unsigned StoreSetEntries = `RAPT_LSU_MDP_ENTRIES,
    parameter int unsigned AllocationBanks = 2,
    parameter int unsigned PcW             = 32,
    localparam int unsigned IOQLen         = $clog2(IOQ_SIZE)
) (
    input logic clock,
    input logic reset,
    input logic flush_pipe,
    input logic [IOQ_SIZE-1:0] head_segment,
    input logic [PcW-1:0] bank_pc[AllocationBanks],
    input logic [PcW-1:0] ioq_pc[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_valid,
    input logic [IOQ_SIZE-1:0] spec_overlap_hit,
    input logic [IOQ_SIZE-1:0] spec_kill_live,
    input logic [IOQ_SIZE-1:0] spec_replay_done,
    input logic [IOQ_SIZE-1:0] ioq_older_unresolved_store,
    input logic [IOQ_SIZE-1:0] alloc_valid_mask,
    input logic [IOQ_SIZE-1:0] ioq_retiring_mask,
    input logic [IOQ_SIZE-1:0] ioq_cancel_mask,
    input logic load_req_valid_q,
    input logic load_req_sel_valid,
    input logic [IOQLen-1:0] load_req_sel_idx,
    input logic head_is_atomic_ready,
    input logic [IOQLen-1:0] active_idx,
    input logic lsu_rvalid,
    input logic lsu_rready,
    input logic lsu_rretry,
    input logic lsu_rmiss,
    input logic b_capture_spec,
    input logic [IOQLen-1:0] b_capture_idx,
    input logic [IOQLen-1:0] b_req_idx_q,
    input logic lsu_rvalid_b,
    input logic lsu_rready_b,
    input logic lsu_rretry_b,
    output logic [IOQ_SIZE-1:0] ioq_mdp_wait,
    output logic [IOQ_SIZE-1:0] ioq_spec_issued,
    output logic [IOQ_SIZE-1:0] ioq_spec_poison
);
  if (StoreSetEntries != 0
      && !(StoreSetEntries > 1 && (StoreSetEntries & (StoreSetEntries - 1)) == 0)) begin : g_invalid_mdp
    $error("StoreSetEntries must be zero or a power of two greater than one");
  end
  localparam bit SpecLoadBypass = StoreSetEntries > 0;
  localparam int MdpIdxBits = StoreSetEntries > 1 ? $clog2(StoreSetEntries) : 1;

  typedef logic [IOQ_SIZE-1:0] slot_mask_t;

  function automatic slot_mask_t oldest_slot(input slot_mask_t candidates,
                                             input slot_mask_t segment);
    slot_mask_t first, winners;
    first = candidates & segment;
    winners = |first ? first : candidates;
    return winners & (~winners + IOQ_SIZE'(1));
  endfunction

  if (SpecLoadBypass) begin : g_mdp
    localparam int MdpDecayShift = 7;
    localparam bit MdpFoldPc = PcW > (1 + 2 * MdpIdxBits);
    localparam int MdpPcHi = MdpFoldPc ? (1 + 2 * MdpIdxBits) : (1 + MdpIdxBits);
    // Counts 3 and 2 predict a dependence. Counts 1 and 0 both predict
    // independence until retraining, so only dependent rows need an age.
    logic [StoreSetEntries-1:0] dependent_q;
    logic fresh_q[StoreSetEntries];
    logic [MdpDecayShift-1:0] mdp_decay_cnt_q;
    logic [MdpIdxBits-1:0] mdp_decay_idx_q;
    logic [AllocationBanks-1:0] bank_mdp_wait;

    function automatic logic [MdpIdxBits-1:0] mdp_pc_index(input logic [MdpPcHi-1:1] pc);
      logic [MdpIdxBits-1:0] lo, hi;
      lo = pc[1+:MdpIdxBits];
      hi = MdpFoldPc ? pc[1+MdpIdxBits+:MdpIdxBits] : '0;
      return lo ^ hi;
    endfunction

    for (genvar b = 0; b < AllocationBanks; b++) begin : g_mdp_lookup
      wire [MdpIdxBits-1:0] bank_idx = mdp_pc_index(bank_pc[b][MdpPcHi-1:1]);
      assign bank_mdp_wait[b] = dependent_q[bank_idx];
    end

    wire slot_mask_t mdp_viol_vec = spec_overlap_hit & ~ioq_spec_poison;
    wire slot_mask_t mdp_viol_oh = oldest_slot(mdp_viol_vec, head_segment);
    wire mdp_viol_valid = |mdp_viol_vec;
    // Fold each resident PC before the late, one-hot oldest violation pick.
    logic [MdpIdxBits-1:0] mdp_viol_idx;
    always_comb begin
      mdp_viol_idx = '0;
      for (int e = 0; e < IOQ_SIZE; e++) begin
        mdp_viol_idx |= {MdpIdxBits{mdp_viol_oh[e]}} & mdp_pc_index(ioq_pc[e][MdpPcHi-1:1]);
      end
    end
    wire mdp_decay_tick = &mdp_decay_cnt_q;

    always_ff @(posedge clock) begin
      if (reset) begin
        mdp_decay_cnt_q <= '0;
        mdp_decay_idx_q <= '0;
      end else begin
        mdp_decay_cnt_q <= mdp_decay_cnt_q + 1'b1;
        if (mdp_decay_tick) mdp_decay_idx_q <= mdp_decay_idx_q + 1'b1;
      end
    end

    // Train and decay share one write address. A collision skips decay
    // globally but advances its cursor.
    wire [MdpIdxBits-1:0] update_idx = mdp_viol_valid ? mdp_viol_idx : mdp_decay_idx_q;
    // A trained row waits for two visits. Freshness is written with every
    // training event and is irrelevant for a clear row, including at reset.
    wire expire = mdp_decay_tick && !fresh_q[mdp_decay_idx_q];
    always_ff @(posedge clock) begin
      if (mdp_viol_valid || mdp_decay_tick) fresh_q[update_idx] <= mdp_viol_valid;
      if (reset) dependent_q <= '0;
      else if (mdp_viol_valid || expire) dependent_q[update_idx] <= mdp_viol_valid;
    end

    wire a_stage_free = !lsu_rretry && (!load_req_valid_q || lsu_rready || lsu_rmiss);
    wire a_capture_res = a_stage_free && (|ioq_valid) && load_req_sel_valid
        && !head_is_atomic_ready;
    wire a_capture_spec = a_capture_res && ioq_older_unresolved_store[load_req_sel_idx];

    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_spec_state
      wire a_resp = lsu_rvalid && lsu_rready && active_idx == IOQLen'(e);
      wire a_abort = lsu_rvalid && !lsu_rready
          && (lsu_rretry || lsu_rmiss) && active_idx == IOQLen'(e);
`ifdef RAPT_LSU_HUM
      wire b_resp = lsu_rvalid_b && lsu_rready_b
          && (!load_req_valid_q || b_req_idx_q != active_idx)
          && b_req_idx_q == IOQLen'(e);
      wire b_abort = lsu_rvalid_b && !lsu_rready_b
          && lsu_rretry_b && b_req_idx_q == IOQLen'(e);
`else
      wire b_resp = 1'b0;
      wire b_abort = 1'b0;
`endif
      always_ff @(posedge clock) begin
        if (reset || flush_pipe) begin
          ioq_mdp_wait[e] <= 1'b0;
          ioq_spec_issued[e] <= 1'b0;
          ioq_spec_poison[e] <= 1'b0;
        end else begin
          if (alloc_valid_mask[e]) begin
            ioq_mdp_wait[e] <= bank_mdp_wait[e%AllocationBanks];
            ioq_spec_issued[e] <= 1'b0;
            ioq_spec_poison[e] <= 1'b0;
          end else if (ioq_retiring_mask[e] || ioq_cancel_mask[e]) begin
            ioq_mdp_wait[e] <= 1'b0;
            ioq_spec_issued[e] <= 1'b0;
            ioq_spec_poison[e] <= 1'b0;
          end else if ((a_capture_spec && load_req_sel_idx == IOQLen'(e))
              || (b_capture_spec && b_capture_idx == IOQLen'(e))) begin
            ioq_spec_issued[e] <= 1'b1;
            ioq_spec_poison[e] <= 1'b0;
          end else if (ioq_spec_issued[e]) begin
            if (a_abort || b_abort || spec_replay_done[e]
                || ((a_resp || b_resp) && spec_kill_live[e])) begin
              ioq_spec_issued[e] <= 1'b0;
              ioq_spec_poison[e] <= 1'b0;
            end else if (a_resp || b_resp) begin
              if (!ioq_older_unresolved_store[e]) ioq_spec_issued[e] <= 1'b0;
            end else if (spec_overlap_hit[e]) begin
              ioq_spec_poison[e] <= 1'b1;
            end else if (!ioq_spec_poison[e] && !ioq_older_unresolved_store[e]) begin
              ioq_spec_issued[e] <= 1'b0;
            end
          end
        end
      end
    end
`ifndef RAPT_LSU_HUM
    wire unused_b = &{1'b0, b_req_idx_q, lsu_rvalid_b, lsu_rready_b, lsu_rretry_b};
`endif
  end else begin : g_no_mdp
    assign ioq_mdp_wait = '0;
    assign ioq_spec_issued = '0;
    assign ioq_spec_poison = '0;
    logic unused_pc;
    always_comb begin
      unused_pc = 1'b0;
      for (int b = 0; b < AllocationBanks; b++) unused_pc ^= ^bank_pc[b];
      for (int e = 0; e < IOQ_SIZE; e++) unused_pc ^= ^ioq_pc[e];
    end
    wire unused_mdp = &{
      1'b0,
      clock,
      reset,
      flush_pipe,
      head_segment,
      unused_pc,
      ioq_valid,
      spec_overlap_hit,
      spec_kill_live,
      spec_replay_done,
      ioq_older_unresolved_store,
      alloc_valid_mask,
      ioq_retiring_mask,
      ioq_cancel_mask,
      load_req_valid_q,
      load_req_sel_valid,
      load_req_sel_idx,
      head_is_atomic_ready,
      active_idx,
      lsu_rvalid,
      lsu_rready,
      lsu_rretry,
      lsu_rmiss,
      b_capture_spec,
      b_capture_idx,
      b_req_idx_q,
      lsu_rvalid_b,
      lsu_rready_b,
      lsu_rretry_b
    };
  end
endmodule
