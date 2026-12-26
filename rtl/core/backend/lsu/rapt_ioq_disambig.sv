`include "rapt.svh"

// Load-store memory disambiguation & violation detection for the IOQ.
//
// Computes head-relative older-entry masks, byte-lane / word-span footprints,
// conservative 16-bit address overlap via rapt_ioq_overlap, older-store /
// acquire / CBO blockers, speculative-load overlap violation flags, and the
// registered early-broadcast memory blocker.
module rapt_ioq_disambig #(
    parameter int unsigned IOQ_SIZE       = 8,
    parameter int unsigned XLEN           = 64,
    parameter bit          SpecLoadBypass = 1'b1,
    localparam int unsigned IOQLen        = $clog2(IOQ_SIZE),
    localparam int unsigned WordOffBits   = $clog2(XLEN / 8),
    localparam int unsigned PageOffBits   = 12
) (
    input logic clock,
    input logic reset,
    input logic flush_pipe,
    input logic [IOQLen-1:0] ioq_head,
    input logic head_mmu_en,
    input logic [IOQ_SIZE-1:0] ioq_valid,
    input logic [IOQ_SIZE-1:0] ioq_wen,
    input logic [IOQ_SIZE-1:0] ioq_atom,
    input logic [IOQ_SIZE-1:0] ioq_acquire,
    input logic ioq_word[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_fp_valid,
    input logic [5:0] ioq_fp_op[IOQ_SIZE],
    input logic [5:0] ioq_alu[IOQ_SIZE],
    input logic [XLEN-1:0] ioq_eff_addr[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_addr_ready,
    input logic [IOQ_SIZE-1:0] ioq_complete,
    input logic [IOQ_SIZE-1:0] ioq_needs_ordered,
    input logic [IOQ_SIZE-1:0] ioq_cancel_mask,
    input logic [IOQ_SIZE-1:0] alloc_valid_mask,
    input logic [IOQ_SIZE-1:0] ioq_mdp_wait,
    input logic [IOQ_SIZE-1:0] ioq_spec_issued,
    input logic [IOQ_SIZE-1:0] ioq_spec_poison,
    output logic [IOQ_SIZE-1:0] head_segment,
    output logic [IOQ_SIZE-1:0] older_slots[IOQ_SIZE],
    output logic [XLEN/8-1:0] byte_lanes[IOQ_SIZE],
    output logic [1:0] ioq_span_words[IOQ_SIZE],
    output logic [IOQ_SIZE-1:0] ioq_overlap[IOQ_SIZE],
    output logic [IOQ_SIZE-1:0] ioq_older_memory_blk,
    output logic [IOQ_SIZE-1:0] ioq_issue_memory_blk,
    output logic [IOQ_SIZE-1:0] ioq_older_unresolved_store,
    output logic [IOQ_SIZE-1:0] spec_overlap_hit,
    output logic [IOQ_SIZE-1:0] spec_kill_live,
    output logic [IOQ_SIZE-1:0] spec_replay_done,
    output logic [IOQ_SIZE-1:0] early_bcast_memory_blk
);
  typedef logic [XLEN/8-1:0] lane_mask_t;
  typedef logic [IOQ_SIZE-1:0] slot_mask_t;

  // A physical alias must share both a word and a byte lane. Fold the
  // distance modulo the word size so the second beat keeps its low lanes.
  function automatic lane_mask_t access_lanes(input logic [WordOffBits-1:0] offset,
                                              input logic [3:0] size_m1);
    lane_mask_t lanes;
    for (int b = 0; b < XLEN / 8; b++) begin
      logic [WordOffBits-1:0] distance;
      distance = WordOffBits'(b) - offset;
      lanes[b] = 4'(distance) <= size_m1;
    end
    return lanes;
  endfunction

  logic [IOQ_SIZE-1:0] word_overlap[IOQ_SIZE];
  // A truncated key can only add conservative store dependencies. The
  // full address remains owned by the entry for translation and traps.
  localparam int CompareBits = 16;
  logic [CompareBits-1:0] ioq_compare_addr[IOQ_SIZE];
  wire [CompareBits-1:0] unused_col_addr[IOQ_SIZE];
  wire [1:0] unused_col_span[IOQ_SIZE];

  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_compare_addr
    wire unused_eff_hi = ^ioq_eff_addr[e][XLEN-1:CompareBits];
    wire unused_alu_hi = ioq_alu[e][5];
    for (genvar o = 0; o < IOQ_SIZE; o++) begin : g_byte_overlap
      // CBO.ZERO covers an aligned 64-byte block even on smaller cache lines.
      // Translation preserves bits 11:6. Keep split loads conservative so a
      // second fragment across a block or page boundary cannot escape.
      wire zero_alias = ioq_alu[o][4:0] ==
      `RAPT_CBO_ZERO_WALU
      && (ioq_eff_addr[e][11:6] == ioq_eff_addr[o][11:6] || |ioq_span_words[e]);
      assign ioq_overlap[e][o] = zero_alias
          || (word_overlap[e][o] && |(byte_lanes[e] & byte_lanes[o]));
    end
    assign unused_col_addr[e] = '0;
    assign unused_col_span[e] = '0;
    // Projecting the comparison key cannot remove a real overlap. Full
    // virtual addresses remain available for translation and precise traps.
    assign ioq_compare_addr[e] = ioq_eff_addr[e][CompareBits-1:0];
  end

  rapt_ioq_overlap #(
      .Xlen(CompareBits),
      .Entries(IOQ_SIZE),
      .WordOffBits(WordOffBits),
      .PageOffBits(PageOffBits)
  ) overlap_check (
      .addr(ioq_compare_addr),
      .span(ioq_span_words),
      .page_only(head_mmu_en),
      .overlap(word_overlap),
      .col_addr(unused_col_addr),
      .col_span(unused_col_span)
  );

  always_comb begin
    for (int i = 0; i < IOQ_SIZE; i++) begin
      automatic logic [3:0] size_m1;
      size_m1 = (4'd1 << ioq_alu[i][1:0]) - 4'd1;
      if (ioq_wen[i]) size_m1 = rapt_pkg::store_bytes(ioq_alu[i][4:0], 4'd4) - 4'd1;
      if (ioq_atom[i]) size_m1 = (XLEN == 32 || ioq_word[i]) ? 4'd3 : 4'd7;
      if (ioq_fp_valid[i] && (ioq_fp_op[i] == `RAPT_FP_OP_FSD || ioq_fp_op[i] == `RAPT_FP_OP_FLD))
        size_m1 = 7;
      byte_lanes[i] = ioq_wen[i] && ioq_alu[i][4:0] == `RAPT_CBO_ZERO_WALU ? '1
          : access_lanes(ioq_eff_addr[i][WordOffBits-1:0], size_m1);
      ioq_span_words[i] = 2'((4'(ioq_eff_addr[i][WordOffBits-1:0]) + size_m1) >> WordOffBits);
    end
  end

  // Split ring order at head. Every search shares the same physical
  // segments, so neither the payload nor the ready vector needs rotation.
  assign head_segment = {IOQ_SIZE{1'b1}} << ioq_head;

  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_older_slots
    localparam slot_mask_t Below = (IOQ_SIZE'(1) << e) - IOQ_SIZE'(1);
    assign older_slots[e] = head_segment[e] ? (head_segment & Below) : (head_segment | Below);
  end

  // Sample disambiguation after a load has a stable prepared address.
  logic [IOQ_SIZE-1:0] ioq_older_memory_blk_comb;
  slot_mask_t barriers, hard_barriers, unresolved_plain_stores, stores, resolved_stores;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_memory_block
    assign stores[e] = ioq_valid[e] && ioq_wen[e];
    assign resolved_stores[e] = stores[e] && ioq_addr_ready[e];
    // An acquire or an unknown store footprint blocks every younger load.
    // Once a store has an address, compare its footprint: word range and
    // byte lanes for ordinary stores, or the aligned 64-byte block for CBO.ZERO.
    wire cbo_zero_store = ioq_alu[e][4:0] == `RAPT_CBO_ZERO_WALU;
    wire cbo_mgmt_store = ioq_alu[e][4:0] == `RAPT_CBO_MGMT_WALU;
    wire cbo_store = cbo_zero_store || cbo_mgmt_store;
    wire unresolved = !ioq_addr_ready[e];
    assign barriers[e] = (ioq_valid[e] && ioq_atom[e] && ioq_acquire[e])
        || (stores[e] && unresolved);
    assign hard_barriers[e] = (ioq_valid[e] && ioq_atom[e]
            && (ioq_acquire[e] || !ioq_addr_ready[e]))
        || (stores[e] && cbo_store);
    assign unresolved_plain_stores[e] = stores[e] && !ioq_atom[e] && !cbo_store
        && !ioq_addr_ready[e];
    assign ioq_older_unresolved_store[e] = |(older_slots[e] & unresolved_plain_stores);
    wire older_resolved_overlap = ioq_valid[e]
        && |(older_slots[e] & resolved_stores & ioq_overlap[e]);
    assign ioq_older_memory_blk_comb[e] = (|(older_slots[e] & barriers))
        || (ioq_valid[e] && |(older_slots[e] & stores & ioq_overlap[e]));
    // A load that gave its request back reads later. Younger loads of the same
    // bytes must wait for it, as they could return an older value otherwise.
    wire older_retry_overlap = |(older_slots[e] & ioq_needs_ordered & ioq_overlap[e]);
    if (SpecLoadBypass) begin : g_spec_blk
      assign ioq_issue_memory_blk[e] = (|(older_slots[e] & hard_barriers)) || older_retry_overlap
          || older_resolved_overlap
          || (ioq_older_unresolved_store[e] && ioq_mdp_wait[e]);
      assign spec_overlap_hit[e] = ioq_valid[e] && ioq_spec_issued[e] && older_resolved_overlap;
      assign spec_kill_live[e] = ioq_spec_poison[e] || spec_overlap_hit[e];
      assign spec_replay_done[e] = ioq_valid[e] && ioq_complete[e] && spec_kill_live[e];
    end else begin : g_nospec_blk
      assign ioq_issue_memory_blk[e] = ioq_older_memory_blk_comb[e] || older_retry_overlap;
      assign spec_overlap_hit[e] = 1'b0;
      assign spec_kill_live[e] = 1'b0;
      assign spec_replay_done[e] = 1'b0;
      wire unused_spec = &{
        1'b0,
        hard_barriers[e],
        older_resolved_overlap,
        ioq_mdp_wait[e],
        ioq_spec_issued[e],
        ioq_spec_poison[e],
        ioq_complete[e]
      };
    end
  end

  // A completed younger load waits for a sampled older-store blocker before
  // early completion. Ordinary load request issue keeps the live check to
  // preserve throughput.
  if (1'b1) begin : g_overlap_stage
    logic [IOQ_SIZE-1:0] blocked_q, ready_q;
    logic page_only_q;
    always_ff @(posedge clock) begin
      if (reset || flush_pipe) begin
        ready_q <= '0;
        page_only_q <= 1'b0;
      end else begin
        page_only_q <= head_mmu_en;
        for (int e = 0; e < IOQ_SIZE; e++) begin
          blocked_q[e] <= ioq_older_memory_blk_comb[e];
          // Reused slots and newly prepared addresses need a fresh sample.
          ready_q[e] <= ioq_valid[e] && !ioq_cancel_mask[e]
              && ioq_addr_ready[e] && !alloc_valid_mask[e];
        end
      end
    end
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_entry
      assign early_bcast_memory_blk[e] = !ready_q[e] || page_only_q != head_mmu_en || blocked_q[e];
    end
  end

  assign ioq_older_memory_blk = ioq_older_memory_blk_comb;
endmodule
