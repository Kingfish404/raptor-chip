// Bind to the production SQ. Its allocation, retirement, recovery and memory
// responses are free inputs. Drain completion is the boundary of this contract.
module formal_sq_commit #(
    parameter int Entries = 4,
    parameter int OwnerBits = 2,
    localparam int IndexBits = $clog2(Entries)
) (
    input logic clock,
    reset,
    flush,
    cancel,
    drain,
    store,
    pair,
    input logic [IndexBits-1:0] head,
    boundary,
    tail,
    input logic [Entries-1:0] valid,
    committed,
    input logic [OwnerBits-1:0] dest[Entries],
    first_owner,
    second_owner,
    input logic cancel_uncommitted
);
  logic past_valid = 0;
  wire [IndexBits-1:0] neighbor = boundary + 1'b1;
  wire [IndexBits-1:0] next_boundary = boundary + IndexBits'(store) + IndexBits'(pair);
  wire two_residents = pair && valid[boundary] && valid[neighbor]
      && !committed[boundary] && !committed[neighbor] && dest[boundary] == first_owner
      && dest[neighbor] == second_owner && first_owner != second_owner;
  always_ff @(posedge clock) begin
    if (!past_valid) assume (reset);
    past_valid <= 1;
    if (past_valid) begin
      commit_boundary : assert (boundary == ($past(reset) ? '0 : $past(next_boundary)));
      if ($past(!reset && flush)) rollback_boundary : assert (tail == boundary);
    end
    cover_wrap : cover (past_valid && !reset && two_residents && (&boundary));
    cover_flush : cover (past_valid && !reset && two_residents && flush);
    cover_cancel : cover (past_valid && !reset && two_residents && cancel_uncommitted);
    cover_drain : cover (past_valid && !reset && two_residents && drain);
  end
  for (genvar e = 0; e < Entries; e++) begin : g_entry
    wire granted = (store && boundary == IndexBits'(e)) || (pair && neighbor == IndexBits'(e));
    wire released = drain && head == IndexBits'(e);
    wire retained = valid[e] && (committed[e] || granted) && !released;
    always_ff @(posedge clock) begin
      if (past_valid) begin
        mark_lifecycle :
        assert (committed[e] == $past(!reset && !released && (committed[e] || granted)));
        if ($past(!reset && retained && (flush || cancel))) preserve_resident : assert (valid[e]);
        if ($past(!reset && flush && !granted && !committed[e]))
          clear_speculation : assert (!valid[e]);
      end
    end
  end
endmodule

bind rapt_lsu_sq formal_sq_commit #(
    .Entries(SQ_SIZE),
    .OwnerBits(ROBLen)
) commit_properties (
    .clock,
    .reset,
    .flush(cmu_bcast.flush_pipe || cmu_bcast.fence_time),
    .cancel(cancel_valid),
    .drain(sq_drain_fire),
    .store(rou_lsu.valid && rou_lsu.store),
    .pair(rou_lsu.valid && rou_lsu.store && rou_lsu.second_store),
    .head(sq_head),
    .boundary(sq_cmt),
    .tail(sq_tail),
    .valid(sq_valid),
    .committed(sq_committed),
    .dest(sq_dest),
    .first_owner(rou_lsu.dest),
    .second_owner(rou_lsu.second_dest),
    .cancel_uncommitted(sq_cancel_any)
);
