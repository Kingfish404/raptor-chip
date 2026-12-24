`include "rapt.svh"

// L1I tag arrays, per-way word-valid masks, N-way hit comparison, and
// fill-way selection for current, crossing, and prefetch lines.
module rapt_l1i_tag_array #(
    parameter int L1I_LEN = `RAPT_L1I_LEN,
    parameter int L1I_LINE_LEN = `RAPT_L1I_LINE_LEN,
    parameter int unsigned L1I_LINE_SIZE = 2 ** L1I_LINE_LEN,
    parameter unsigned L1I_N_WAYS = `RAPT_L1I_N_WAYS,
    parameter unsigned L1iTagW = 22,
    parameter unsigned L1iSize = 2 ** L1I_LEN,
    parameter unsigned L1iWayW = L1I_N_WAYS > 1 ? $clog2(L1I_N_WAYS) : 1,
    parameter int InstallW = 64
) (
    input logic clock,
    input logic reset,

    input logic [L1I_LEN-1:0] addr_idx,
    input logic [L1I_LEN-1:0] addr_idx_next4,
    input logic [L1I_LINE_LEN-1:0] addr_offset,
    input logic [L1I_LINE_LEN-1:0] addr_offset_next,
    input logic [L1iTagW-1:0] addr_tag,
    input logic [L1iTagW-1:0] addr_tag_next4,
    input logic [L1iTagW-1:0] demand_tag_next4,
    input logic next_crosses_line,

    input logic l1i_fill_en,
    input logic l1i_tag_valid_set,
    input logic l1i_tag_inv,
    input logic [L1iWayW-1:0] install_way_q,
    input logic [L1I_LEN-1:0] idx_fetch,
    input logic [L1iTagW-1:0] tag_fetch,
    input logic [L1I_LEN-1:0] install_valid_idx_q,
    input logic [L1I_LINE_LEN-1:0] install_valid_off_q,
    input logic install_pair_q,
    input logic [L1iWayW-1:0] fill_victims[2],

    output logic [L1I_LINE_SIZE-1:0] valid_curr[L1I_N_WAYS],
    output logic [L1I_LINE_SIZE-1:0] valid_next[L1I_N_WAYS],
    output logic [L1I_LINE_SIZE-1:0] valid_next4[L1I_N_WAYS],
    output logic [L1I_N_WAYS-1:0] way_tag_match,
    output logic [L1I_N_WAYS-1:0] way_tag_match_next,
    output logic [L1I_N_WAYS-1:0] way_tag_match_next4,
    output logic [L1I_N_WAYS-1:0] demand_match_next4,
    output logic [L1I_N_WAYS-1:0] way_hit,
    output logic [L1I_N_WAYS-1:0] way_hit_next,
    output logic [L1iWayW-1:0] hit_way_sel,
    output logic [L1iWayW-1:0] hit_next_way_sel,
    output logic [L1iWayW-1:0] fill_way_calc,
    output logic [L1iWayW-1:0] fill_way_next_calc,
    output logic [L1iWayW-1:0] fill_way_pf_calc
);
  logic [L1iTagW-1:0] tag_rdata_curr[L1I_N_WAYS];
  logic [L1iTagW-1:0] tag_rdata_next4[L1I_N_WAYS];
  logic [L1I_N_WAYS-1:0] tag_valid_curr, tag_valid_next4;
  logic [L1I_N_WAYS-1:0] fill_tag_match;

`ifdef RAPT_SVA_ACTIVE
  wire [L1I_LINE_SIZE-1:0] fill_word_mask =
      (install_pair_q ? L1I_LINE_SIZE'({(InstallW/32){1'b1}}) : L1I_LINE_SIZE'(1))
      << install_valid_off_q;
`endif

  // The second tag read tracks the line containing pc+4, which also
  // covers pc+2 when pc[1]==1.
  generate
    for (genvar w = 0; w < L1I_N_WAYS; w++) begin : gen_way_tag
      rapt_l1i_tagmem #(
          .L1I_LEN(L1I_LEN),
          .TAG_W(L1iTagW),
          .L1I_SIZE(L1iSize)
      ) u_tagmem (
          .clock(clock),
          .reset(reset),
          .raddr_curr(addr_idx),
          .rtag_curr(tag_rdata_curr[w]),
          .rvalid_curr(tag_valid_curr[w]),
          .raddr_next4(addr_idx_next4),
          .rtag_next4(tag_rdata_next4[w]),
          .rvalid_next4(tag_valid_next4[w]),
          .wen(l1i_fill_en && (install_way_q == L1iWayW'(w))),
          .waddr_idx(idx_fetch),
          .wtag(tag_fetch),
          .wtag_match(fill_tag_match[w]),
          .valid_set(l1i_tag_valid_set && (install_way_q == L1iWayW'(w))),
          .valid_set_idx(idx_fetch),
          .inv(l1i_tag_inv)
      );
    end
  endgenerate

  // A refill either sets its word or replaces the line's whole mask.
  // Bit enables express that directly, without a third mask read port or
  // a full-vector read/modify/write path. Tag validity owns bulk clears.
  for (genvar w = 0; w < L1I_N_WAYS; w++) begin : g_valid_way
    wire fill_write = l1i_fill_en && install_way_q == L1iWayW'(w);
    for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_word
      logic words[L1iSize];
      wire selected_word = install_valid_off_q == L1I_LINE_LEN'(word_idx)
          || (install_pair_q
              && install_valid_off_q == L1I_LINE_LEN'(word_idx & ~(InstallW/32 - 1)));
      always_ff @(posedge clock) begin
        if (fill_write && (!fill_tag_match[w] || selected_word))
          words[install_valid_idx_q] <= selected_word;
      end
      assign valid_curr[w][word_idx] = words[addr_idx];
      assign valid_next4[w][word_idx] = words[addr_idx_next4];
    end
    assign valid_next[w] = next_crosses_line ? valid_next4[w] : valid_curr[w];
`ifdef RAPT_SVA_ACTIVE
    logic [L1I_LINE_SIZE-1:0] reference_words[L1iSize];
    logic mask_curr_matches, mask_next_matches;
    always_ff @(posedge clock) begin
      if (fill_write)
        reference_words[idx_fetch] <= fill_tag_match[w]
          ? reference_words[idx_fetch] | fill_word_mask : fill_word_mask;
    end
    assign mask_curr_matches = valid_curr[w] == reference_words[addr_idx];
    assign mask_next_matches = valid_next4[w] == reference_words[addr_idx_next4];
    `RAPT_SVA_IMPLY(clock, reset, L1I_WORD_MASK_CURRENT, tag_valid_curr[w], mask_curr_matches)
    `RAPT_SVA_IMPLY(clock, reset, L1I_WORD_MASK_NEXT, tag_valid_next4[w], mask_next_matches)
`endif
  end

  // --- L1I Tag Comparison (N-way set-associative, line-level tags) ---
  generate
    for (genvar w = 0; w < L1I_N_WAYS; w++) begin : gen_way_hit
      assign way_tag_match[w] = tag_valid_curr[w] && (tag_rdata_curr[w] == addr_tag);
      assign way_tag_match_next4[w] = tag_valid_next4[w] && tag_rdata_next4[w] == addr_tag_next4;
      // Wrapped demand words own the next-line port. Compare their tag in
      // parallel with FDIP translation, which only steers non-wrapping probes.
      assign demand_match_next4[w] = tag_valid_next4[w] && tag_rdata_next4[w] == demand_tag_next4;
      assign way_tag_match_next[w] = next_crosses_line ? demand_match_next4[w] : way_tag_match[w];
      assign way_hit[w] = way_tag_match[w] && valid_curr[w][addr_offset];
      assign way_hit_next[w] = way_tag_match_next[w] && valid_next[w][addr_offset_next];
    end
  endgenerate

  always_comb begin
    hit_way_sel = '0;
    for (int w = int'(L1I_N_WAYS) - 1; w >= 0; w--) if (way_hit[w]) hit_way_sel = L1iWayW'(w);
    hit_next_way_sel = '0;
    for (int w = int'(L1I_N_WAYS) - 1; w >= 0; w--)
    if (way_hit_next[w]) hit_next_way_sel = L1iWayW'(w);
  end

  rapt_cache_fill_select #(
      .Ways(L1I_N_WAYS)
  ) u_fill_current (
      .match_way(way_tag_match),
      .valid_way(tag_valid_curr),
      .victim(fill_victims[0]),
      .selected(fill_way_calc)
  );
  rapt_cache_fill_select #(
      .Ways(L1I_N_WAYS)
  ) u_fill_next (
      .match_way(way_tag_match_next),
      .valid_way(next_crosses_line ? tag_valid_next4 : tag_valid_curr),
      .victim(fill_victims[1]),
      .selected(fill_way_next_calc)
  );
  rapt_cache_fill_select #(
      .Ways(L1I_N_WAYS)
  ) u_fill_pf (
      .match_way(way_tag_match_next4),
      .valid_way(tag_valid_next4),
      .victim(fill_victims[1]),
      .selected(fill_way_pf_calc)
  );
endmodule
