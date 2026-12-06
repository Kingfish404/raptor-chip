// Baseline control and flop payload; RAM alternatives omitted from the shadow.
`include "rapt.svh"

// Ordered instruction stream, not a queue of indivisible fetch/rename groups.
// Valid inputs and accepted outputs are contiguous prefixes. Flush cancels both.
module stream_queue_shadow #(
    parameter type ItemT = logic [31:0],
    parameter int Depth = 8,
    parameter int InWidth = 2,
    parameter int OutWidth = 2,
    parameter bit ReclaimSameCycle = 1'b1,
    parameter bit FallThrough = 1'b0
) (
    input logic clock,
    reset,
    flush,
    input ItemT in_data[InWidth],
    input logic in_valid[InWidth],
    output logic in_ready[InWidth],
    output ItemT out_data[OutWidth],
    output logic out_valid[OutWidth],
    input logic out_ready[OutWidth],
    output logic [$clog2(Depth+1)-1:0] occupancy
);
  localparam int PtrBits = rapt_pkg::index_bits(Depth);
  logic [PtrBits-1:0] head, tail;
  logic [PtrBits-1:0] push_index[InWidth];
  int unsigned push_count, pop_count;
  function automatic int unsigned advance(input int unsigned ptr, input int unsigned amount);
    int unsigned sum;
    // Reachable pointers are below Depth and each advance is at most Depth.
    // One subtraction suffices, including non-power-of-two depths.
    sum = ptr + amount;
    return sum >= Depth ? sum - Depth : sum;
  endfunction
  if (!(Depth > 0 && InWidth > 0 && OutWidth > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_stream_queue configuration");
  end
  if (!(Depth >= InWidth && Depth >= OutWidth)) begin : g_invalid_config_1
    $error("Invalid rapt_stream_queue configuration");
  end
  for (genvar s = 0; s < OutWidth; s++) begin : g_read
    wire from_input = FallThrough && occupancy == 0 && s < InWidth;
    assign out_valid[s] = !flush && !reset && (from_input ? in_valid[s%InWidth]
                                                          : int'(occupancy) > s);
  end
  // Transfers are contiguous prefixes; each count is the leading run length.
  logic [OutWidth-1:0] pop_prefix;
  for (genvar s = 0; s < OutWidth; s++) begin : g_pop_prefix
    if (s == 0) begin : g_first
      assign pop_prefix[s] = out_valid[s] && out_ready[s];
    end else begin : g_next
      assign pop_prefix[s] = pop_prefix[s-1] && out_valid[s] && out_ready[s];
    end
  end
  assign pop_count = $countones(pop_prefix);
  // ReclaimSameCycle preserves the normal full-rate queue contract.  Pipeline
  // boundaries that participate in a wider ready/flush feedback path can turn
  // it off so readiness depends only on registered occupancy.
  for (genvar s = 0; s < InWidth; s++) begin : g_ready
    assign in_ready[s] = !flush && !reset
        && s < Depth - int'(occupancy) + (ReclaimSameCycle ? pop_count : 0);
    assign push_index[s] = PtrBits'(advance(int'(tail), s));
  end
  logic [InWidth-1:0] push_prefix;
  for (genvar s = 0; s < InWidth; s++) begin : g_push_prefix
    if (s == 0) begin : g_first
      assign push_prefix[s] = in_valid[s] && in_ready[s];
    end else begin : g_next
      assign push_prefix[s] = push_prefix[s-1] && in_valid[s] && in_ready[s];
    end
  end
  assign push_count = $countones(push_prefix);
  always_ff @(posedge clock) begin
    if (reset || flush) begin
      head <= '0;
      tail <= '0;
      occupancy <= '0;
    end else begin
      head <= PtrBits'(advance(int'(head), pop_count));
      tail <= PtrBits'(advance(int'(tail), push_count));
      occupancy <= $clog2(Depth + 1)'(int'(occupancy) + push_count - pop_count);
    end
  end
  begin : g_flop_payload
    // Each entry owns its storage update. Accepted slots have distinct indices;
    // enqueue replaces a reclaimed entry after its old value is consumed.
    ItemT storage[Depth];
    for (genvar s = 0; s < OutWidth; s++) begin : g_read
      assign out_data[s] = FallThrough && occupancy == 0 && s < InWidth
          ? in_data[s%InWidth] : storage[advance(
          int'(head), s
      )];
    end
    for (genvar e = 0; e < Depth; e++) begin : g_entry
      always_ff @(posedge clock) begin
        if (!reset && !flush) begin
          for (int s = 0; s < InWidth; s++)
          if (s < push_count && push_index[s] == PtrBits'(e)) storage[e] <= in_data[s];
        end
      end
    end
  end
  for (genvar s = 1; s < InWidth; s++) begin : g_input_contract
    `RAPT_SVA_IMPLY(clock, reset || flush, STREAM_INPUT_PREFIX, in_valid[s], in_valid[s-1])
  end
  for (genvar s = 1; s < OutWidth; s++) begin : g_output_contract
    `RAPT_SVA_IMPLY(clock, reset || flush, STREAM_ACCEPT_PREFIX, out_valid[s] && out_ready[s],
                    out_valid[s-1] && out_ready[s-1])
  end
  `RAPT_SVA(clock, reset, STREAM_CAPACITY, int'(occupancy) <= Depth)
  `RAPT_SVA(clock, reset, STREAM_POINTER_RANGE, int'(head) < Depth && int'(tail) < Depth)
endmodule
