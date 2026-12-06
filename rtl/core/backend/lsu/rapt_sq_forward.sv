`include "rapt.svh"

// Read-only view of the ordered SQ. All load ports use identical alias and
// youngest-store rules; a younger partial match must block an older full one.
module rapt_sq_forward #(
    parameter int Xlen = `RAPT_XLEN,
    parameter int Entries = `RAPT_SQ_SIZE,
    parameter int ReadPorts = 2,
    parameter bit NarrowForward = 1'b1,
    parameter int IndexBits = $clog2(Entries),
    // Use registered neighbour block numbers of each resident store instead
    // of incrementing addresses inside every CAM lane.
    parameter bit PrecomputedBlocks = 1'b0,
    // The SQ can store the group tag of a centered 16-word alias window.
    parameter bit CenteredAddress = 1'b0
) (
    input logic [IndexBits-1:0] head,
    input logic [Entries-1:0] valid,
    input logic [Entries-1:0] stale_context,
    input logic [Xlen-1:0] store_addr[Entries],
    // Only the precomputed-neighbor mode consumes these two optional inputs.
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [Xlen-$clog2(Xlen/8)-3:0] store_next_block[Entries],
    input logic [Xlen-$clog2(Xlen/8)-3:0] store_prev_block[Entries],
    /* verilator lint_on UNUSEDSIGNAL */
    input logic [Xlen-1:0] store_data[Entries],
    input logic [4:0] store_alu[Entries],
    input logic store_fp64[Entries],
    input logic [7:0] full_store_mask,
    input logic mmu_enabled,
    input logic [ReadPorts-1:0] narrow_allowed,
    input logic alloc_valid,
    input logic [4:0] alloc_alu,
    input logic [Xlen-1:0] load_addr[ReadPorts],
    input logic [3:0] load_size_m1[ReadPorts],
    output logic [ReadPorts-1:0] conflict,
    output logic [ReadPorts-1:0] forward_valid,
    output logic [Xlen-1:0] forward_data[ReadPorts]
);
  localparam int GroupSize = Entries < 4 ? Entries : 4;
  localparam int Groups = Entries / GroupSize;
  localparam int OffsetBits = $clog2(Xlen / 8);
  // Number of additional machine words touched, including RV32 FSD's
  // possible third word. Keep the original VA across split-store drain.
  // Neighbour block numbers wrap within either a full address or a page
  // offset. Only the low two word bits need subtraction inside the CAM.
  function automatic logic word_in_store(
      input logic [Xlen-1:0] store_va, input logic [Xlen-OffsetBits-3:0] store_next,
      input logic [Xlen-OffsetBits-3:0] store_prev, input logic [Xlen-1:0] load_va,
      input logic [1:0] span, input logic [1:0] load_span, input logic page_only);
    logic [1:0] delta, reverse_delta;
    logic borrow_word, reverse_borrow, same_block, next_block, previous_block;
    delta = load_va[OffsetBits+:2] - store_va[OffsetBits+:2];
    reverse_delta = store_va[OffsetBits+:2] - load_va[OffsetBits+:2];
    borrow_word = load_va[OffsetBits+:2] < store_va[OffsetBits+:2];
    reverse_borrow = store_va[OffsetBits+:2] < load_va[OffsetBits+:2];
    if (page_only) begin
      same_block = load_va[11:OffsetBits+2] == store_va[11:OffsetBits+2];
      next_block = load_va[11:OffsetBits+2] == store_next[9-OffsetBits:0];
      previous_block = load_va[11:OffsetBits+2] == store_prev[9-OffsetBits:0];
    end else begin
      same_block = load_va[Xlen-1:OffsetBits+2] == store_va[Xlen-1:OffsetBits+2];
      next_block = load_va[Xlen-1:OffsetBits+2] == store_next;
      previous_block = load_va[Xlen-1:OffsetBits+2] == store_prev;
    end
    return ((borrow_word ? next_block : same_block) && delta <= span)
        || ((reverse_borrow ? previous_block : same_block) && reverse_delta <= load_span);
  endfunction
  function automatic logic [3:0] store_size_m1(input logic [4:0] alu);
    return rapt_pkg::store_bytes(alu, 4'd1) - 4'd1;
  endfunction
  localparam int WordBytes = Xlen / 8;
  function automatic logic [WordBytes-1:0] byte_span_mask(input logic [OffsetBits-1:0] offset,
                                                          input logic [3:0] size_m1);
    logic [WordBytes-1:0] mask;
    mask = '0;
    for (int b = 0; b < WordBytes; b++) begin
      if (5'(b) >= 5'(offset) && 5'(b) <= (5'(offset) + 5'(size_m1))) mask[b] = 1'b1;
    end
    return mask;
  endfunction
  logic [1:0] store_words[Entries];
  logic [WordBytes-1:0] store_byte_mask[Entries];
  for (genvar entry_idx = 0; entry_idx < Entries; entry_idx++) begin : g_span
    wire [3:0] entry_sz_m1 = store_fp64[entry_idx] ? 4'd7 : (rapt_pkg::store_bytes(
        store_alu[entry_idx], 4'd4
    ) - 4'd1);
    assign store_words[entry_idx] =
        2'((4'(store_addr[entry_idx][OffsetBits-1:0]) + entry_sz_m1) >> OffsetBits);
    assign store_byte_mask[entry_idx] = byte_span_mask(
        store_addr[entry_idx][OffsetBits-1:0], entry_sz_m1
    );
  end
  logic zero_pending;
  if (!(Entries > 1 && (Entries & (Entries - 1)) == 0 && IndexBits == $clog2(
          Entries
      ) && ReadPorts > 0)) begin : g_invalid_config
    $error("Invalid rapt_sq_forward configuration");
  end
  always_comb begin
    zero_pending = alloc_valid && alloc_alu == `RAPT_CBO_ZERO_WALU;
    for (int entry_idx = 0; entry_idx < Entries; entry_idx++)
    zero_pending |= valid[entry_idx] && store_alu[entry_idx] == `RAPT_CBO_ZERO_WALU;
  end
  for (genvar port_idx = 0; port_idx < ReadPorts; port_idx++) begin : g_read
    logic [1:0] load_words;
    logic [WordBytes-1:0] load_byte_mask;
    logic [Entries-1:0] word_match, slot_match, before_head, candidates, winner, eligible;
    logic [Xlen-1:0] winner_data;
    logic [OffsetBits-1:0] winner_offset;
    assign load_words = 2'((4'(load_addr[port_idx][OffsetBits-1:0])
                            + load_size_m1[port_idx]) >> OffsetBits);
    assign load_byte_mask = byte_span_mask(
        load_addr[port_idx][OffsetBits-1:0], load_size_m1[port_idx]
    );
    // Compare physical slots before selecting by age. Rotating wide address
    // and data arrays by head would replicate a mux in front of every CAM lane.
    for (genvar entry_idx = 0; entry_idx < Entries; entry_idx++) begin : g_match
      // A retained store can belong to a previous translation context, even
      // when the current load is Bare. Stale VA equality cannot forward data.
      logic same_word;
      if (CenteredAddress) begin : g_centered
        localparam int GroupLsb = OffsetBits + 4;
        wire [3:0] store_slot = store_addr[entry_idx][OffsetBits+:4];
        wire [3:0] load_slot = load_addr[port_idx][OffsetBits+:4];
        wire [3:0] ahead = load_slot - store_slot;
        wire [3:0] behind = store_slot - load_slot;
        // The stored word is in slots 4..11 of its chosen window. A span of
        // at most three words in either direction therefore stays in it.
        wire shifted = store_slot[3] == store_slot[2];
        wire increment = shifted && load_slot[3];
        wire [Xlen-GroupLsb-1:0] load_group = load_addr[port_idx][Xlen-1:GroupLsb];
        wire [Xlen-GroupLsb-1:0] next_group = load_group + 1'b1;
        wire [Xlen-GroupLsb-1:0] store_group = store_addr[entry_idx][Xlen-1:GroupLsb];
        wire low_match = increment
            ? store_group[11-GroupLsb:0] == next_group[11-GroupLsb:0]
            : store_group[11-GroupLsb:0] == load_group[11-GroupLsb:0];
        wire high_match = increment
            ? store_group[Xlen-GroupLsb-1:12-GroupLsb] == next_group[Xlen-GroupLsb-1:12-GroupLsb]
            : store_group[Xlen-GroupLsb-1:12-GroupLsb] == load_group[Xlen-GroupLsb-1:12-GroupLsb];
        assign same_word = low_match && high_match && load_slot == store_slot;
        assign word_match[entry_idx] = valid[entry_idx] && low_match
            && (high_match || mmu_enabled || stale_context[entry_idx])
            && (ahead <= 4'(store_words[entry_idx]) || behind <= 4'(load_words));
      end else begin : g_neighbors
        wire [Xlen-OffsetBits-3:0] block_number = store_addr[entry_idx][Xlen-1:OffsetBits+2];
        wire [Xlen-OffsetBits-3:0] next_block = PrecomputedBlocks
            ? store_next_block[entry_idx] : block_number + 1'b1;
        wire [Xlen-OffsetBits-3:0] previous_block = PrecomputedBlocks
            ? store_prev_block[entry_idx] : block_number - 1'b1;
        assign same_word = store_addr[entry_idx][Xlen-1:OffsetBits]
            == load_addr[port_idx][Xlen-1:OffsetBits];
        assign word_match[entry_idx] = valid[entry_idx] && word_in_store(
            store_addr[entry_idx], next_block, previous_block, load_addr[port_idx],
            store_words[entry_idx], load_words, mmu_enabled || stale_context[entry_idx]
        );
      end
      // Byte offsets within a word are page-invariant. When NarrowForward is
      // enabled, disjoint byte ranges in the same single-word access do not
      // conflict and never block older covering stores or L1D reads.
      assign slot_match[entry_idx] = word_match[entry_idx]
          && (!NarrowForward || store_words[entry_idx] != 2'd0 || load_words != 2'd0
              || (|(store_byte_mask[entry_idx] & load_byte_mask)));
      wire [4:0] load_end_byte = 5'(load_addr[port_idx][OffsetBits-1:0])
          + 5'(load_size_m1[port_idx]);
      wire [4:0] store_end_byte = 5'(store_addr[entry_idx][OffsetBits-1:0])
          + 5'(store_size_m1(store_alu[entry_idx]));
      wire narrow_eligible = NarrowForward && narrow_allowed[port_idx] && !store_fp64[entry_idx]
          && store_words[entry_idx] == 0
          && (store_alu[entry_idx] inside {`RAPT_SB_WSTRB, `RAPT_SH_WSTRB,
                                           `RAPT_SW_WSTRB, `RAPT_SD_WSTRB})
          && store_addr[entry_idx][OffsetBits-1:0] <= load_addr[port_idx][OffsetBits-1:0]
          && load_end_byte <= store_end_byte;
      assign eligible[entry_idx] = !stale_context[entry_idx]
          && load_words == 0
          && same_word
          && ((store_addr[entry_idx][OffsetBits-1:0] == '0
                  && 8'(store_alu[entry_idx]) == full_store_mask)
              || narrow_eligible);
      if (entry_idx == Entries - 1) begin : g_last
        assign before_head[entry_idx] = 1'b0;
      end else begin : g_not_last
        assign before_head[entry_idx] = slot_match[entry_idx] && IndexBits'(entry_idx) < head;
      end
    end
    // Ring order is head..Entries-1, then 0..head-1. The highest matching
    // index in the second segment wins, or the highest overall if it is empty.
    // Choose among ALL aliases: a younger partial/stale store blocks an older
    // full store, so eligibility must not participate in priority selection.
    assign candidates = (|before_head) ? before_head : slot_match;
    // The caller qualifies the incoming handoff for possible aliasing. It is
    // younger than every resident store and cannot supply forwarding data yet.
    assign conflict[port_idx] = zero_pending || alloc_valid || (|slot_match);
    assign forward_valid[port_idx] = !zero_pending && !alloc_valid && (|(winner & eligible));
    // Resolve priority locally before crossing group boundaries with data.
    // A group with no match may read any lane; its output is masked below.
    wire [Groups-1:0] group_hit, group_pick;
    wire [Xlen-1:0] group_data[Groups];
    wire [OffsetBits-1:0] group_offset[Groups];
    for (genvar g = 0; g < Groups; g++) begin : g_group
      localparam int Base = g * GroupSize;
      localparam int LaneBits = $clog2(GroupSize);
      wire [GroupSize-1:0] hits = candidates[Base+:GroupSize];
      logic [LaneBits-1:0] lane;
      always_comb begin
        lane = '0;
        for (int k = 1; k < GroupSize; k++) if (hits[k]) lane = LaneBits'(k);
      end
      assign group_hit[g] = |hits;
      if (g == Groups - 1) assign group_pick[g] = group_hit[g];
      else assign group_pick[g] = group_hit[g] && !(|group_hit[Groups-1:g+1]);
      assign group_data[g] = store_data[Base + int'(lane)];
      assign group_offset[g] = store_addr[Base + int'(lane)][OffsetBits-1:0];
      for (genvar k = 0; k < GroupSize; k++)
        assign winner[Base+k] = group_pick[g] && lane == LaneBits'(k);
    end
    always_comb begin
      winner_data = '0;
      winner_offset = '0;
      for (int g = 0; g < Groups; g++) begin
        winner_data |= group_data[g] & {Xlen{group_pick[g]}};
        winner_offset |= group_offset[g] & {OffsetBits{group_pick[g]}};
      end
    end
    assign forward_data[port_idx] = NarrowForward
        ? winner_data << (winner_offset * 8) : winner_data;
`ifdef RAPT_SVA_ACTIVE
    always_comb begin
      SQ_FORWARD_WINNER_ONEHOT_a :
      assert final ($onehot0(winner))
      else $fatal(1, "SQ_FORWARD_WINNER_ONEHOT");
    end
`endif
  end
endmodule
