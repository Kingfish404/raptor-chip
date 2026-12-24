// Low-priority physical +1 streams shared by L1I and L1D.
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_prefetcher #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int ID_W = 4,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter int BoomNormalMshrs = 5,
    parameter int Streams = 4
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
  localparam int WordBytes = DataW / 8;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int IndexBits = L2_LEN;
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
    localparam int SlotBits = $clog2(Streams);
    localparam int PaBits = rapt_pkg::PmaAddrW < TagLsb + TagBits
                            ? rapt_pkg::PmaAddrW : TagLsb + TagBits;
    localparam int LineBits = PaBits - OffsetBits;
    typedef logic [LineBits-1:0] line_t;
    typedef logic [SlotBits-1:0] slot_t;

    if (Streams < 2 || (Streams & (Streams - 1)) != 0) begin : g_bad_streams
      $error("L2 stream count must be a power of two >= 2");
    end

    // Each queue entry describes a contiguous run. next_q is the next
    // expected demand. ahead_q lines of its window have already been
    // examined, including the registered issue head. Advancing the window
    // preserves that overlap without reissuing the same lookups.
    logic [Streams-1:0] valid_q, match, pending, same_next;
    line_t next_q[Streams];
    logic [2:0] degree_q[Streams], ahead_q[Streams];
    // Four consecutive lines have distinct low two line bits. Record only
    // successful prefetch allocations within that stream's live window.
    logic [3:0] allocated_q[Streams];
    slot_t replace_q, cursor_q, train_slot, select_slot;
    logic head_valid_q;
    line_t head_line_q;
    slot_t head_slot_q, lookup_slot_q;
    logic lookup_valid_q;
    logic [LineBits:0] successor;
    line_t candidate[Streams];
    logic [Streams-1:0] legal;
    logic [XLEN-1:0] event_addr;
    line_t event_line;
    logic eval_read, eval_secondary, miss, instruction, useful, train;
    logic [2:0] new_degree;
    logic [Streams-1:0] rotated;
    logic [SlotBits-1:0] offset;
    logic [$clog2(BoomNormalMshrs+1)-1:0] free_count;
    logic blocked, flush, conflict, discard, refill_head, candidate_ok, can_grow;

    assign flush = cbo_inval_i || cbo_busy_i;
    assign blocked = reset || flush || any_write_in_flight_i || s_awvalid_i;
    assign eval_read = rs_is_hit_i && r_pf_check_i && !r_prefetch_i;
    assign eval_secondary = !eval_read && ms_secondary_accept_i && s_arlen_i != 0;
    assign event_addr = eval_read ? r_addr_i : s_araddr_i;
    assign event_line = line_t'(rapt_pkg::canonical_addr(event_addr) >> OffsetBits);
    assign instruction = (eval_read ? r_id_i : s_arid_i) == ID_W'(1);
    assign miss = eval_read && !r_hit_i;
    assign successor = {1'b0, event_line} + 1'b1;
    // On a three-slot build, allow growth only with the whole table free.
    assign can_grow = int'(free_count) >= (BoomNormalMshrs == 3 ? 3 : 4);

    // A secondary counts as useful only for the exact allocated line.
    // A demand miss on an old allocation is negative feedback.
    always_comb begin
      train_slot = replace_q;
      for (int s = 0; s < Streams; s++) begin
        match[s] = valid_q[s] && next_q[s] == event_line;
        same_next[s] = valid_q[s] && next_q[s] == successor[LineBits-1:0];
        if (match[s]) train_slot = slot_t'(s);
      end
      useful = |match && allocated_q[train_slot][event_line[1:0]] && !miss;
      // A repeated miss must not consume another stream entry.
      train = ((miss && !(|same_next)) || (|match && (eval_read || (eval_secondary && useful))))
          && cacheable_line({event_addr[XLEN-1:OffsetBits], {OffsetBits{1'b0}}});

      // L1I starts on a cold miss. L1D first demonstrates a +1 stride.
      // Grow by one per useful line. Back off on misses, uncredited hits
      // or pressure. Zero denotes an unconfirmed data stream.
      new_degree = instruction ? 3'd2 : 3'd0;
      if (|match) begin
        new_degree = 3'd2;
        if (useful && can_grow)
          new_degree = degree_q[train_slot] == 3'd4 ? 3'd4 : degree_q[train_slot] + 1'b1;
      end
    end

    // Compute and bound each candidate from registered state in parallel
    // with training. Neither PA carry nor the PMA checks follow arbitration.
    for (genvar s = 0; s < Streams; s++) begin : g_candidate
      wire [LineBits:0] sum = {1'b0, next_q[s]} + (LineBits + 1)'(ahead_q[s]);
      assign candidate[s] = sum[LineBits-1:0];
      assign legal[s] = !sum[LineBits] && cacheable_line(
          XLEN'({candidate[s], {OffsetBits{1'b0}}})
      );
    end

    always_comb begin
      for (int s = 0; s < Streams; s++) begin
        pending[s] = valid_q[s] && ahead_q[s] < degree_q[s]
            && (can_grow || ahead_q[s] < 2)
            && !(train && (same_next[s] || train_slot == slot_t'(s)));
      end
      rotated = Streams'({pending, pending} >> cursor_q);
      offset = '0;
      for (int s = Streams - 1; s >= 0; s--) if (rotated[s]) offset = slot_t'(s);
      select_slot = cursor_q + offset;
      candidate_ok = legal[select_slot];
    end

    // Recheck live ownership after any stall. Skip a conflicting set rather
    // than let a single busy set hold up unrelated streams.
    always_comb begin
      free_count = '0;
      conflict = 1'b0;
      for (int s = 0; s < BoomNormalMshrs; s++) begin
        if (!ms_slot_valid_i[s]) free_count = free_count + 1'b1;
        if (ms_slot_valid_i[s] && ms_set_i[s] == head_line_q[IndexBits-1:0]) conflict = 1'b1;
      end
    end
    assign discard = conflict || (train && (head_line_q == event_line || same_next[head_slot_q]
        || (train_slot == head_slot_q && !(|match))));
    assign pf_addr_o = XLEN'({head_line_q, {OffsetBits{1'b0}}});
    assign pf_pending_o = head_valid_q;
    assign pf_issue_o = head_valid_q && issue_ready_i && !blocked && !conflict && free_count >= 2;
    assign refill_head = !head_valid_q || pf_issue_o || discard;

    always_ff @(posedge clock) begin
      if (reset || flush) begin
        valid_q <= '0;
        replace_q <= '0;
        cursor_q <= '0;
        head_valid_q <= 1'b0;
        lookup_valid_q <= 1'b0;
      end else begin
        // The read FSM resolves this lookup in R_HIT on the next cycle.
        lookup_valid_q <= pf_issue_o;
        if (pf_issue_o) lookup_slot_q <= head_slot_q;
        if (refill_head) begin
          head_valid_q <= |pending && candidate_ok;
          if (|pending) begin
            head_slot_q <= select_slot;
            head_line_q <= candidate[select_slot];
            cursor_q <= select_slot + 1'b1;
          end
        end
        if (train && !(|match)) replace_q <= replace_q + 1'b1;
        for (int s = 0; s < Streams; s++) begin
          if (train && train_slot == slot_t'(s)) begin
            valid_q[s] <= !successor[LineBits];
            next_q[s] <= successor[LineBits-1:0];
            degree_q[s] <= new_degree;
            ahead_q[s] <= match[s] && ahead_q[s] != 0 ? ahead_q[s] - 1'b1 : '0;
            if (match[s]) allocated_q[s][event_line[1:0]] <= 1'b0;
            else allocated_q[s] <= '0;
          end else if (train && same_next[s]) begin
            // Two converging streams now have the same successor.
            valid_q[s] <= 1'b0;
          end else begin
            if (refill_head && |pending && select_slot == slot_t'(s))
              ahead_q[s] <= candidate_ok ? ahead_q[s] + 1'b1 : 3'd4;
            if (lookup_valid_q && lookup_slot_q == slot_t'(s)
                && rs_is_hit_i && r_prefetch_i && ms_alloc_invalidate_i)
              allocated_q[s][r_addr_i[OffsetBits+:2]] <= 1'b1;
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
