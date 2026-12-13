// L2 next-line / L1D stream prefetcher.
// Trains on L1I misses/prefetch-hits and sequential L1D miss streams, issuing
// low-priority internal lookups when foreground port owners are idle.
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_prefetcher #(
    parameter int XLEN = 64,
    parameter int ID_W = 4,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter int BoomNormalMshrs = 5
) (
    input  logic                       clock,
    input  logic                       reset,
    input  logic                       cbo_inval_i,
    input  logic                       cbo_busy_i,
    input  logic                       any_write_in_flight_i,
    input  logic                       s_awvalid_i,
    input  logic                       issue_ready_i,
    input  logic                       rs_is_hit_i,
    input  logic                       r_pf_check_i,
    input  logic                       r_prefetch_i,
    input  logic                       r_hit_i,
    input  logic [XLEN-1:0]            r_addr_i,
    input  logic [ID_W-1:0]            r_id_i,
    input  logic                       ms_alloc_invalidate_i,
    input  logic                       ms_secondary_accept_i,
    input  logic [7:0]                 s_arlen_i,
    input  logic [XLEN-1:0]            s_araddr_i,
    input  logic [ID_W-1:0]            s_arid_i,
    input  logic [BoomNormalMshrs-1:0] ms_slot_valid_i,
    input  logic [L2_LEN-1:0]          ms_set_i[BoomNormalMshrs],
    output logic                       pf_pending_o,
    output logic [XLEN-1:0]            pf_addr_o,
    output logic                       pf_issue_o
);
  localparam int WordBytes = XLEN / 8;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int IndexBits = L2_LEN;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;

  function automatic logic cacheable(input logic [XLEN-1:0] a);
    logic [XLEN-1:0] physical;
    physical = rapt_pkg::canonical_addr(a);
    return rapt_pkg::addr_upper_valid(
        a
    ) && (!BoomBankedStore || (64'(physical) >> (TagLsb + TagBits)) == '0) &&
        (rapt_pkg::addr_in_pmem(
        a
    ) || (rapt_pkg::PmemBytes < 64'h80000000 && physical >= XLEN'('ha0000000) &&
          physical < XLEN'('ha2000000)));
  endfunction

  function automatic logic cacheable_line(input logic [XLEN-1:0] a);
    return cacheable(a) && cacheable(a | XLEN'((1 << OffsetBits) - 1));
  endfunction

  if (BoomBankedStore) begin : g_prefetcher
    localparam int PfHistEntries = 4;
    localparam int PageLineBits = 12 - OffsetBits;
    localparam int PfHistIndexBits = $clog2(PfHistEntries);

    logic pf_pending_q;
    logic [XLEN-1:0] pf_addr_q;
    logic [PfHistEntries-1:0] pf_hist_valid_q;
    logic [XLEN-1:OffsetBits] pf_hist_line_q[PfHistEntries];
    logic [PfHistIndexBits-1:0] pf_hist_ptr_q;
    logic [PfHistEntries-1:0] l1d_stream_valid_q;
    logic [XLEN-1:OffsetBits] l1d_stream_line_q[PfHistEntries];
    logic [PfHistIndexBits-1:0] l1d_stream_ptr_q;

    logic pf_eval_hit, pf_eval_sec, pf_ev_valid, pf_ev_is_l1i, pf_ev_is_miss;
    logic pf_ev_same_page, pf_ev_hist_hit, pf_next_in_hist, pf_next_in_mshr;
    logic pf_l1d_seq_hit, pf_trigger, pf_ms_set_conflict;
    logic [PfHistIndexBits-1:0] pf_l1d_seq_idx;
    logic [PfHistEntries-1:0] pf_hist_match_vec;
    logic [XLEN-1:0] pf_ev_addr, pf_ev_next_addr;
    logic [XLEN-1:OffsetBits] pf_ev_line, pf_ev_next_line;

    // Reserve one free MSHR for demand. Only issue an internal lookup when
    // every foreground port owner has declined the current cycle.
    assign pf_issue_o = pf_pending_q && issue_ready_i && !pf_ms_set_conflict;
    assign pf_pending_o = pf_pending_q;
    assign pf_addr_o = pf_addr_q;

    assign pf_eval_hit = rs_is_hit_i && r_pf_check_i;
    assign pf_eval_sec = !pf_eval_hit && ms_secondary_accept_i && (s_arlen_i != 8'd0);
    assign pf_ev_valid = pf_eval_hit || pf_eval_sec;
    assign pf_ev_addr = pf_eval_hit ? r_addr_i : s_araddr_i;
    assign pf_ev_is_l1i = pf_eval_hit ? (r_id_i == ID_W'(1)) : (s_arid_i == ID_W'(1));
    assign pf_ev_is_miss = pf_eval_hit && !r_hit_i;
    assign pf_ev_line = pf_ev_addr[XLEN-1:OffsetBits];
    assign pf_ev_same_page = (pf_ev_addr[11:OffsetBits] != {PageLineBits{1'b1}});
    assign pf_ev_next_addr = {
      pf_ev_addr[XLEN-1:12], pf_ev_addr[11:OffsetBits] + 1'b1, {OffsetBits{1'b0}}
    };
    assign pf_ev_next_line = pf_ev_next_addr[XLEN-1:OffsetBits];

    always_comb begin
      pf_hist_match_vec = '0;
      pf_next_in_hist = 1'b0;
      pf_next_in_mshr = 1'b0;
      pf_ms_set_conflict = 1'b0;
      pf_l1d_seq_hit = 1'b0;
      pf_l1d_seq_idx = '0;
      for (int h = 0; h < PfHistEntries; h++) begin
        if (pf_hist_valid_q[h] && pf_hist_line_q[h] == pf_ev_line) pf_hist_match_vec[h] = 1'b1;
        if (pf_hist_valid_q[h] && pf_hist_line_q[h] == pf_ev_next_line) pf_next_in_hist = 1'b1;
        if (l1d_stream_valid_q[h]
            && l1d_stream_line_q[h][XLEN-1:12] == pf_ev_line[XLEN-1:12]
            && l1d_stream_line_q[h][11:OffsetBits] != {PageLineBits{1'b1}}
            && (l1d_stream_line_q[h][11:OffsetBits] + 1'b1) == pf_ev_line[11:OffsetBits]) begin
          pf_l1d_seq_hit = 1'b1;
          pf_l1d_seq_idx = PfHistIndexBits'(h);
        end
      end
      for (int s = 0; s < BoomNormalMshrs; s++) begin
        if (ms_slot_valid_i[s] && ms_set_i[s] == pf_ev_next_addr[IndexMsb:IndexLsb])
          pf_next_in_mshr = 1'b1;
        if (ms_slot_valid_i[s] && ms_set_i[s] == pf_addr_q[IndexMsb:IndexLsb])
          pf_ms_set_conflict = 1'b1;
      end
      pf_ev_hist_hit = |pf_hist_match_vec;
      pf_trigger = pf_ev_valid && pf_ev_same_page && cacheable_line(pf_ev_next_addr)
          && !pf_next_in_mshr && !pf_next_in_hist
          && (pf_ev_is_l1i ? (pf_ev_is_miss || pf_ev_hist_hit)
                           : (pf_ev_hist_hit || (pf_ev_is_miss && pf_l1d_seq_hit)));
    end

    always_ff @(posedge clock) begin
      if (reset) begin
        pf_pending_q <= 1'b0;
        pf_addr_q <= '0;
        pf_hist_valid_q <= '0;
        pf_hist_ptr_q <= '0;
        l1d_stream_valid_q <= '0;
        l1d_stream_ptr_q <= '0;
        for (int h = 0; h < PfHistEntries; h++) begin
          pf_hist_line_q[h] <= '0;
          l1d_stream_line_q[h] <= '0;
        end
      end else begin
        if (cbo_busy_i || any_write_in_flight_i || s_awvalid_i) begin
          pf_pending_q <= 1'b0;
        end else if (pf_trigger) begin
          pf_pending_q <= 1'b1;
          pf_addr_q <= pf_ev_next_addr;
        end else if (pf_issue_o) begin
          pf_pending_q <= 1'b0;
        end

        if (cbo_inval_i) begin
          pf_hist_valid_q <= '0;
        end else begin
          if (pf_ev_valid) begin
            for (int h = 0; h < PfHistEntries; h++) begin
              if (pf_hist_match_vec[h]) pf_hist_valid_q[h] <= 1'b0;
            end
          end
          if (rs_is_hit_i && r_prefetch_i && ms_alloc_invalidate_i) begin
            pf_hist_valid_q[pf_hist_ptr_q] <= 1'b1;
            pf_hist_line_q[pf_hist_ptr_q] <= r_addr_i[XLEN-1:OffsetBits];
            pf_hist_ptr_q <= pf_hist_ptr_q + 2'd1;
          end
        end

        if (pf_ev_valid && !pf_ev_is_l1i && (pf_ev_is_miss || pf_ev_hist_hit)) begin
          if (pf_l1d_seq_hit) begin
            l1d_stream_line_q[pf_l1d_seq_idx] <= pf_ev_line;
          end else begin
            l1d_stream_valid_q[l1d_stream_ptr_q] <= 1'b1;
            l1d_stream_line_q[l1d_stream_ptr_q] <= pf_ev_line;
            l1d_stream_ptr_q <= l1d_stream_ptr_q + 2'd1;
          end
        end
      end
    end
  end else begin : g_no_prefetcher
    assign pf_pending_o = 1'b0;
    assign pf_addr_o = '0;
    assign pf_issue_o = 1'b0;
  end
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
