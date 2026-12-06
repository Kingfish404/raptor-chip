// Bind directly to the production IOQ so recovery, dispatch and memory inputs stay free.
module formal_ioq_rewind #(
    parameter int Entries = 8,
    localparam int Idx = $clog2(Entries)
) (
    input logic clock,
    reset,
    flush,
    rewind,
    miss,
    wake,
    busy,
    input logic request_a,
    request_b,
    store_check,
    input logic [Idx-1:0] miss_index,
    index_a,
    index_b,
    head,
    store_index,
    input logic [Entries-1:0] parked,
    younger,
    atomic_op,
    store_op
);
  bit sampled = 0;
  logic [Entries-1:0] expected;
  always_ff @(posedge clock) begin
    sampled <= 1;
    for (int i = 0; i < Entries; i++) begin
      expected[i] <= !reset && !flush && !wake && !(rewind && younger[i])
          && (parked[i] || (miss && miss_index == Idx'(i)));
    end
  end

  wire synchronous_busy = (request_a && younger[index_a]) || (request_b && younger[index_b])
      || (|(atomic_op & younger)) || (store_op[head] && younger[head])
      || (store_check && younger[store_index]);
  always_comb begin
    parked_transition : assert (!sampled || parked == expected);
    younger_busy : assert (busy == synchronous_busy);
  end
endmodule

bind rapt_lsu_ioq formal_ioq_rewind #(
    .Entries(IOQ_SIZE)
) rewind_properties (
    .clock,
    .reset,
    .flush(cmu_bcast.flush_pipe),
    .rewind(cancel_valid),
    .miss(exu_lsu.rvalid && exu_lsu.rmiss),
    .wake(exu_lsu.miss_wake),
    .busy(lsu_younger_busy),
    .request_a(load_req_valid_q),
    .request_b(b_req_valid_q),
    .store_check(store_check_selected),
    .miss_index(active_idx),
    .index_a(load_req_idx_q),
    .index_b(b_req_idx_q),
    .head(ioq_head),
    .store_index(store_check_idx),
    .parked(ioq_miss_wait),
    .younger(ioq_younger),
    .atomic_op(ioq_atom),
    .store_op(ioq_wen)
);
