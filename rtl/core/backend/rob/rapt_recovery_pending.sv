// One oldest outstanding recovery transaction. New older requests supersede
// younger ones; ties keep the existing owner, then the lowest candidate port.
// Ages are ROB-ring distances from the CURRENT head, never raw index order.
// The transaction holds slot + generation atomically. A revoked/reused slot
// cannot keep an old request alive. Cancellation acknowledgements and generation
// wrap protection remain integration responsibilities; full flush ends lifetime.
module rapt_recovery_pending #(
    parameter int Entries = 128,
    parameter int Ports = 5,
    parameter int Xlen = 32,
    parameter int GenerationBits = 4,
    parameter int IndexBits = Entries > 1 ? $clog2(Entries) : 1,
    parameter logic [Ports-1:0] PortMask = '1,
    // The ROB supplies qualified completions. Standalone candidates are untrusted.
    parameter bit CandidatesValidated = 1'b0
) (
    input logic clock,
    reset,
    flush,
    input logic [Entries-1:0] live,
    input logic [GenerationBits-1:0] owner_generation[Entries],
    input logic [IndexBits-1:0] head,
    input logic candidate_valid[Ports],
    input logic [IndexBits-1:0] candidate_index[Ports],
    input logic [Xlen-1:0] candidate_target[Ports],
    input logic [GenerationBits-1:0] candidate_generation[Ports],
    output logic pending,
    output logic [IndexBits-1:0] owner,
    output logic [Xlen-1:0] target,
    output logic [GenerationBits-1:0] generation
);
  localparam int ActivePorts = $countones(PortMask);
  localparam int Sources = ActivePorts > 0 ? ActivePorts : 1;
  localparam int TreeLeaves = 1 << $clog2(Sources);
  localparam int TreeNodes = 2 * TreeLeaves;
  wire tree_valid[TreeNodes];
  wire selected[TreeNodes];
  wire beats_held[TreeNodes];
  wire [IndexBits:0] tree_order[TreeNodes];
  localparam int PayloadBits = IndexBits + GenerationBits + Xlen;
  wire [PayloadBits-1:0] payload[TreeLeaves];

  function automatic int active_port(input int ordinal);
    int count;
    count = 0;
    for (int p = 0; p < Ports; p++) begin
      if (PortMask[p]) begin
        if (count == ordinal) return p;
        count++;
      end
    end
    return 0;
  endfunction

  function automatic logic [IndexBits:0] order_key(input logic [IndexBits-1:0] index);
    // Owners at or above head precede all wrapped owners. Within each half
    // numerical order is age order, including on a non-power-of-two ring.
    return {index < head, index};
  endfunction

  wire held_valid = pending && int'(owner) < Entries && live[owner]
      && owner_generation[owner] == generation;
  for (genvar leaf = 0; leaf < TreeLeaves; leaf++) begin : g_leaf
    if (leaf < ActivePorts) begin : g_candidate
      localparam int Port = active_port(leaf);
      assign beats_held[TreeLeaves+leaf] = tree_order[TreeLeaves+leaf] < order_key(owner);
      if (CandidatesValidated) begin : g_accepted
        assign tree_valid[TreeLeaves+leaf] = candidate_valid[Port];
      end else begin : g_validate
        wire [IndexBits-1:0] index = candidate_index[Port];
        assign tree_valid[TreeLeaves + leaf] = candidate_valid[Port] && int'(index) < Entries
            && live[index] && owner_generation[index] == candidate_generation[Port];
      end
      assign payload[leaf] = selected[TreeLeaves+leaf]
          ? {candidate_index[Port], candidate_generation[Port], candidate_target[Port]} : '0;
      assign tree_order[TreeLeaves + leaf] = order_key(candidate_index[Port]);
    end else begin : g_padding
      assign payload[leaf] = '0;
      assign tree_valid[TreeLeaves + leaf] = 1'b0;
      assign beats_held[TreeLeaves+leaf] = 1'b0;
      assign tree_order[TreeLeaves + leaf] = '0;
    end
  end

  // Parallel leaf ages feed a balanced oldest-wins reduction. This keeps the
  // completion-port scaling logarithmic instead of creating a priority chain.
  for (genvar node = 1; node < TreeLeaves; node++) begin : g_reduce
    wire choose_left = tree_valid[2*node]
        && (!tree_valid[2*node+1] || tree_order[2*node] <= tree_order[2*node+1]);
    assign beats_held[node] = choose_left ? beats_held[2*node] : beats_held[2*node+1];
    assign tree_valid[node] = tree_valid[2*node] || tree_valid[2*node+1];
    assign selected[2*node] = selected[node] && choose_left;
    assign selected[2*node+1] = selected[node] && !choose_left;
    assign tree_order[node] = choose_left ? tree_order[2*node] : tree_order[2*node+1];
  end

  // Select the candidate payload in parallel with validating the held owner.
  assign selected[1] = 1'b1;
  logic [PayloadBits-1:0] next_payload;
  always_comb begin
    next_payload = '0;
    for (int i = 0; i < ActivePorts; i++) next_payload |= payload[i];
  end

  wire keep_pending = !reset && !flush && (held_valid || tree_valid[1]);
  always_ff @(posedge clock) begin
    pending <= keep_pending;
    if (!keep_pending) {owner, generation, target} <= '0;
    else if (tree_valid[1] && (!held_valid || beats_held[1]))
      {owner, generation, target} <= next_payload;
  end
  if (!(Entries > 0 && Ports > 0 && Xlen > 0 && GenerationBits > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_recovery_pending configuration");
  end
  if (IndexBits < (Entries > 1 ? $clog2(Entries) : 1)) begin : g_invalid_index_width
    $error("Invalid rapt_recovery_pending configuration: insufficient index width");
  end
`ifdef RAPT_ASSERT_EN
`ifndef SYNTHESIS
  always_ff @(posedge clock) if (!reset) assert (int'(head) < Entries);
`endif
`endif
endmodule
