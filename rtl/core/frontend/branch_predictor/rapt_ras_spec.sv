// Fetch/decode/commit speculative return address stack with O(1) branch
// checkpoint recovery via a committed-ring + retagged speculative NOS queue.
//
// Three ordered views share one architectural ring stack (`commit_data`):
//   - committed: exact Depth-entry ring buffer, never overwritten by speculation.
//   - decode:    NOS push queue (`SpecDepth` entries) for uncommitted calls only.
//                On `commit_push`, the oldest speculative slot retags live
//                references into `commit_data`, so repeated leaf calls never
//                clobber older committed caller frames.
//   - fetch:     tiny delta NOS buffer layered atop decode/committed for 0-cycle
//                fetch-stage return prediction, rolled back to decode on IDU
//                resteers and to checkpoint/committed on backend recovery.
module rapt_ras_spec #(
    parameter int Depth = 16,
    parameter int Xlen = 32,
    parameter int SpecDepth = 1 << $clog2(Depth > 1 ? Depth : 1),
    parameter int FetchBufDepth = (SpecDepth < 4) ? SpecDepth : 4,
    parameter int IndexBits = (Depth > 1 ? $clog2(Depth) : 1),
    parameter int SpecBits = (SpecDepth > 1 ? $clog2(SpecDepth) : 1),
    parameter int FetchBufBits = (FetchBufDepth > 1 ? $clog2(FetchBufDepth) : 1),
    parameter int CountBits = $clog2(Depth + 1),
    parameter int CheckpointBits = 1 + 2 * SpecBits + CountBits
) (
    input logic clock,
    input logic reset,
    input logic clear,
    input logic flush,
    input logic decode_recover,
    input logic execute_recover,
    input logic [CheckpointBits-1:0] execute_ckpt,
    input logic fetch_push,
    input logic fetch_pop,
    input logic [Xlen-1:0] fetch_addr,
    input logic spec_push,
    input logic spec_pop,
    input logic [Xlen-1:0] spec_addr,
    input logic commit_push,
    input logic commit_pop,
    input logic [Xlen-1:0] commit_addr,
    output logic fetch_full,
    output logic fetch_top_valid,
    output logic [Xlen-1:0] fetch_top_addr,
    output logic top_valid,
    output logic [Xlen-1:0] top_addr,
    output logic [CheckpointBits-1:0] snapshot_ckpt
);
  typedef struct packed {
    logic [IndexBits-1:0] next_index;
    logic [CountBits-1:0] count;
  } commit_meta_t;

  // Committed exact ring stack.
  logic [Depth-1:0][Xlen-1:1] commit_data;
  commit_meta_t committed, next_committed;
  logic [IndexBits-1:0] commit_write_index;

  // Decode-ordered speculative NOS queue (uncommitted calls only).
  logic [Xlen-1:1] spec_addr_q[SpecDepth];
  logic spec_nos_in_spec[SpecDepth];
  logic [SpecBits-1:0] spec_nos_idx[SpecDepth];
  logic decode_tos_in_spec;
  logic [SpecBits-1:0] decode_tos_idx, spec_head, spec_tail;
  logic [CountBits-1:0] decode_count;

  logic decode_after_pop_in_spec, next_decode_in_spec;
  logic [SpecBits-1:0] decode_after_pop_idx, next_decode_idx, next_spec_tail;
  logic [CountBits-1:0] decode_after_pop_count, next_decode_count;

  // Fetch-ordered delta NOS stack (loc: 2'b10=fetch_buf, 2'b01=spec_q, 2'b00=commit).
  localparam logic [1:0] LocCommit = 2'b00, LocSpec = 2'b01, LocFetch = 2'b10;
  logic [Xlen-1:1] fetch_buf_addr[FetchBufDepth];
  logic [1:0] fetch_buf_nos_loc[FetchBufDepth];
  logic [SpecBits-1:0] fetch_buf_nos_idx[FetchBufDepth];
  logic [1:0] fetch_tos_loc, fetch_after_pop_loc, next_fetch_loc;
  logic [SpecBits-1:0] fetch_tos_idx, fetch_after_pop_idx, next_fetch_idx;
  logic [FetchBufBits-1:0] fetch_alloc, next_fetch_alloc;
  logic [CountBits-1:0] fetch_count, fetch_after_pop_count, next_fetch_count;

  // Fetch and decode accept calls in program order, including repeated calls
  // with identical link PCs. A pop changes the stack but does not retire a push.
  logic [FetchBufDepth-1:0] fetch_pending;
  logic [FetchBufBits-1:0] fetch_confirm;
  wire decode_retag = spec_push && fetch_pending[fetch_confirm];
  assign fetch_full = fetch_pending[fetch_alloc];

  function automatic logic [FetchBufBits-1:0] advance_fetch(input logic [FetchBufBits-1:0] idx);
    return idx == FetchBufBits'(FetchBufDepth - 1) ? '0 : idx + 1'b1;
  endfunction

  function automatic logic [IndexBits-1:0] previous(input logic [IndexBits-1:0] ptr);
    return ptr == 0 ? IndexBits'(Depth - 1) : ptr - 1'b1;
  endfunction

  function automatic logic [Xlen-1:1] payload(input logic [Xlen-1:0] addr);
    return addr[Xlen-1:1];
  endfunction

  function automatic commit_meta_t advance_commit(input commit_meta_t old_state, input logic push,
                                                  input logic pop);
    commit_meta_t result;
    result = old_state;
    if (pop && result.count != 0) begin
      result.next_index = previous(result.next_index);
      result.count = result.count - 1'b1;
    end
    if (push) begin
      result.next_index = result.next_index == IndexBits'(Depth - 1)
          ? '0 : result.next_index + 1'b1;
      if (result.count < CountBits'(Depth)) result.count = result.count + 1'b1;
    end
    return result;
  endfunction

  assign next_committed = advance_commit(committed, commit_push, commit_pop);
  assign commit_write_index = commit_pop && committed.count != 0
      ? previous(committed.next_index) : committed.next_index;
  wire commit_retag = commit_push && !flush && (spec_head != spec_tail);

  // Decode-stage next state (before and after commit retag).
  always_comb begin
    if (spec_pop && decode_count != 0) begin
      decode_after_pop_in_spec = decode_tos_in_spec ? spec_nos_in_spec[decode_tos_idx] : 1'b0;
      decode_after_pop_idx = decode_tos_in_spec
          ? spec_nos_idx[decode_tos_idx]
          : SpecBits'(previous(decode_tos_idx[IndexBits-1:0]));
      decode_after_pop_count = decode_count - 1'b1;
    end else begin
      decode_after_pop_in_spec = decode_tos_in_spec;
      decode_after_pop_idx = decode_tos_idx;
      decode_after_pop_count = decode_count;
    end
    if (commit_retag && decode_after_pop_in_spec && decode_after_pop_idx == spec_head) begin
      decode_after_pop_in_spec = 1'b0;
      decode_after_pop_idx = SpecBits'(commit_write_index);
    end
    if (spec_push) begin
      next_decode_in_spec = 1'b1;
      next_decode_idx = spec_tail;
      next_spec_tail = spec_tail + SpecBits'(1);
      next_decode_count = (decode_after_pop_count < CountBits'(Depth))
          ? (decode_after_pop_count + 1'b1) : CountBits'(Depth);
    end else begin
      next_decode_in_spec = decode_after_pop_in_spec;
      next_decode_idx = decode_after_pop_idx;
      next_spec_tail = spec_tail;
      next_decode_count = decode_after_pop_count;
    end
  end

  wire exec_in_spec_raw = execute_ckpt[CheckpointBits-1];
  wire [SpecBits-1:0] exec_idx_raw = execute_ckpt[CountBits+SpecBits+:SpecBits];
  wire [SpecBits-1:0] exec_tail = execute_ckpt[CountBits+:SpecBits];
  wire [CountBits-1:0] exec_count = execute_ckpt[CountBits-1:0];
  wire exec_retag = commit_retag && exec_in_spec_raw && exec_idx_raw == spec_head;
  wire exec_in_spec = exec_retag ? 1'b0 : exec_in_spec_raw;
  wire [SpecBits-1:0] exec_idx = exec_retag ? SpecBits'(commit_write_index) : exec_idx_raw;

  // Fetch-stage next state.
  wire [FetchBufBits-1:0] fetch_tos_buf_idx = fetch_tos_idx[FetchBufBits-1:0];
  always_comb begin
    if (fetch_pop && fetch_count != 0) begin
      if (fetch_tos_loc == LocFetch) begin
        fetch_after_pop_loc = fetch_buf_nos_loc[fetch_tos_buf_idx];
        fetch_after_pop_idx = fetch_buf_nos_idx[fetch_tos_buf_idx];
      end else if (fetch_tos_loc == LocSpec) begin
        fetch_after_pop_loc = {1'b0, spec_nos_in_spec[fetch_tos_idx]};
        fetch_after_pop_idx = spec_nos_idx[fetch_tos_idx];
      end else begin
        fetch_after_pop_loc = LocCommit;
        fetch_after_pop_idx = SpecBits'(previous(fetch_tos_idx[IndexBits-1:0]));
      end
      fetch_after_pop_count = fetch_count - 1'b1;
    end else begin
      fetch_after_pop_loc = fetch_tos_loc;
      fetch_after_pop_idx = fetch_tos_idx;
      fetch_after_pop_count = fetch_count;
    end
    if (commit_retag && fetch_after_pop_loc == LocSpec && fetch_after_pop_idx == spec_head) begin
      fetch_after_pop_loc = LocCommit;
      fetch_after_pop_idx = SpecBits'(commit_write_index);
    end
    // Retag the post-pop pointer before a simultaneous push saves its NOS.
    if (decode_retag && fetch_after_pop_loc == LocFetch
        && fetch_after_pop_idx == SpecBits'(fetch_confirm)) begin
      fetch_after_pop_loc = LocSpec;
      fetch_after_pop_idx = spec_tail;
    end
    if (fetch_push) begin
      next_fetch_loc = LocFetch;
      next_fetch_idx = SpecBits'(fetch_alloc);
      next_fetch_alloc = advance_fetch(fetch_alloc);
      next_fetch_count = (fetch_after_pop_count < CountBits'(Depth))
          ? (fetch_after_pop_count + 1'b1) : CountBits'(Depth);
    end else begin
      next_fetch_loc = fetch_after_pop_loc;
      next_fetch_idx = fetch_after_pop_idx;
      next_fetch_alloc = fetch_alloc;
      next_fetch_count = fetch_after_pop_count;
    end
  end

  assign top_valid = decode_count != 0;
  assign top_addr = top_valid
      ? {(decode_tos_in_spec
              ? spec_addr_q[decode_tos_idx]
              : commit_data[decode_tos_idx[IndexBits-1:0]]),
          1'b0}
      : '0;
  assign snapshot_ckpt = {
    next_decode_in_spec, next_decode_idx, next_spec_tail, next_decode_count
  };

  assign fetch_top_valid = fetch_count != 0;
  assign fetch_top_addr = fetch_top_valid
      ? {(fetch_tos_loc == LocFetch
              ? fetch_buf_addr[fetch_tos_buf_idx]
              : fetch_tos_loc == LocSpec
                  ? spec_addr_q[fetch_tos_idx]
                  : commit_data[fetch_tos_idx[IndexBits-1:0]]),
          1'b0}
      : '0;

  wire [IndexBits-1:0] commit_top_idx = previous(next_committed.next_index);
  always_ff @(posedge clock) begin
    for (int e = 0; e < Depth; e++) begin
      if (commit_push && commit_write_index == IndexBits'(e))
        commit_data[e] <= payload(commit_addr);
    end
    for (int e = 0; e < SpecDepth; e++) begin
      if (!flush && !execute_recover && spec_push && spec_tail == SpecBits'(e)) begin
        spec_addr_q[e] <= payload(spec_addr);
        spec_nos_in_spec[e] <= decode_after_pop_in_spec;
        spec_nos_idx[e] <= decode_after_pop_idx;
      end else if (commit_retag && spec_nos_in_spec[e] && spec_nos_idx[e] == spec_head) begin
        spec_nos_in_spec[e] <= 1'b0;
        spec_nos_idx[e] <= SpecBits'(commit_write_index);
      end
    end
    for (int f = 0; f < FetchBufDepth; f++) begin
      if (!reset && !clear && !flush && !execute_recover && !decode_recover
          && fetch_push && fetch_alloc == FetchBufBits'(f)) begin
        fetch_buf_addr[f] <= payload(fetch_addr);
        fetch_buf_nos_loc[f] <= fetch_after_pop_loc;
        fetch_buf_nos_idx[f] <= fetch_after_pop_idx;
      end else if (decode_retag && fetch_buf_nos_loc[f] == LocFetch
          && fetch_buf_nos_idx[f] == SpecBits'(fetch_confirm)) begin
        fetch_buf_nos_loc[f] <= LocSpec;
        fetch_buf_nos_idx[f] <= spec_tail;
      end else if (commit_retag && fetch_buf_nos_loc[f] == LocSpec
          && fetch_buf_nos_idx[f] == spec_head) begin
        fetch_buf_nos_loc[f] <= LocCommit;
        fetch_buf_nos_idx[f] <= SpecBits'(commit_write_index);
      end
    end

    if (reset || clear || flush || execute_recover || decode_recover) begin
      fetch_confirm <= '0;
      fetch_pending <= '0;
    end else begin
      if (decode_retag) begin
        fetch_pending[fetch_confirm] <= 1'b0;
        fetch_confirm <= advance_fetch(fetch_confirm);
      end
      if (fetch_push) fetch_pending[fetch_alloc] <= 1'b1;
    end

    committed <= next_committed;
    if (flush) begin
      spec_head <= '0;
      spec_tail <= '0;
      decode_tos_in_spec <= 1'b0;
      decode_tos_idx <= SpecBits'(commit_top_idx);
      decode_count <= next_committed.count;
      fetch_tos_loc <= LocCommit;
      fetch_tos_idx <= SpecBits'(commit_top_idx);
      fetch_alloc <= '0;
      fetch_count <= next_committed.count;
    end else if (execute_recover) begin
      if (commit_retag) spec_head <= spec_head + SpecBits'(1);
      spec_tail <= exec_tail;
      decode_tos_in_spec <= exec_in_spec;
      decode_tos_idx <= exec_idx;
      decode_count <= exec_count;
      fetch_tos_loc <= {1'b0, exec_in_spec};
      fetch_tos_idx <= exec_idx;
      fetch_alloc <= '0;
      fetch_count <= exec_count;
    end else begin
      if (commit_retag) spec_head <= spec_head + SpecBits'(1);
      spec_tail <= next_spec_tail;
      decode_tos_in_spec <= next_decode_in_spec;
      decode_tos_idx <= next_decode_idx;
      decode_count <= next_decode_count;
      if (decode_recover) begin
        fetch_tos_loc <= {1'b0, next_decode_in_spec};
        fetch_tos_idx <= next_decode_idx;
        fetch_alloc <= '0;
        fetch_count <= next_decode_count;
      end else begin
        fetch_tos_loc <= next_fetch_loc;
        fetch_tos_idx <= next_fetch_idx;
        fetch_alloc <= next_fetch_alloc;
        fetch_count <= next_fetch_count;
      end
    end

    if (reset || clear) begin
      committed <= '0;
      spec_head <= '0;
      spec_tail <= '0;
      decode_tos_in_spec <= 1'b0;
      decode_tos_idx <= '0;
      decode_count <= '0;
      fetch_tos_loc <= LocCommit;
      fetch_tos_idx <= '0;
      fetch_alloc <= '0;
      fetch_count <= '0;
    end
  end

  if (!(Depth > 0 && Xlen > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_ras_spec configuration");
  end
endmodule
