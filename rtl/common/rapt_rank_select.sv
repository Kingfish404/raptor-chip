// Select the first NumSelect available identities in ascending index order.
// Shared bounded-count up/down trees replace cascaded priority encoders. All
// ranks are computed independently of acceptance; the owner consumes a prefix.
module rapt_rank_select #(
    parameter int Entries   = 128,
    parameter int NumSelect = 4,
    parameter int IndexBits = Entries > 1 ? $clog2(Entries) : 1
) (
    input logic [Entries-1:0] available,
    output logic found[NumSelect],
    output logic [IndexBits-1:0] index[NumSelect]
);
  localparam int Leaves = 2 ** $clog2(Entries);
  localparam int CountBits = $clog2(NumSelect + 1);
  logic [CountBits-1:0] count[2*Leaves], before_count[2*Leaves];
  function automatic logic [CountBits-1:0] capped_add(input logic [CountBits-1:0] left,
                                                      input logic [CountBits-1:0] right);
    logic [CountBits:0] sum;
    sum = {1'b0, left} + {1'b0, right};
    return sum > (CountBits + 1)'(NumSelect) ? CountBits'(NumSelect) : CountBits'(sum);
  endfunction
  assign count[0] = '0;
  assign before_count[0] = '0;
  assign before_count[1] = '0;
  for (genvar e = 0; e < Leaves; e++) begin : g_leaf
    if (e < Entries) begin : g_available
      assign count[Leaves+e] = CountBits'(available[e]);
    end else begin : g_pad
      assign count[Leaves+e] = '0;
    end
  end
  for (genvar n = 1; n < Leaves; n++) begin : g_tree
    assign count[n] = capped_add(count[2*n], count[2*n+1]);
    assign before_count[2*n] = before_count[n];
    assign before_count[2*n+1] = capped_add(before_count[n], count[2*n]);
  end
  // For one or two slots, dispatch can check capacity in parallel with
  // index selection. enough[n][k] means subtree n has at least k+1 entries.
  // Wider selectors share the binary count tree to limit fanout.
  if (NumSelect <= 2) begin : g_fast_capacity
    logic [NumSelect-1:0] enough[2*Leaves];
    assign enough[0] = '0;
    for (genvar e = 0; e < Leaves; e++) begin : g_leaf
      if (e < Entries) begin : g_available
        assign enough[Leaves+e] = NumSelect'(available[e]);
      end else begin : g_pad
        assign enough[Leaves+e] = '0;
      end
    end
    for (genvar n = 1; n < Leaves; n++) begin : g_node
      for (genvar k = 0; k < NumSelect; k++) begin : g_threshold
        logic [k+1:0] split;
        assign split[0] = enough[2*n][k];
        assign split[k+1] = enough[2*n+1][k];
        for (genvar i = 1; i <= k; i++) begin : g_both
          assign split[i] = enough[2*n][i-1] && enough[2*n+1][k-i];
        end
        assign enough[n][k] = |split;
      end
    end
    for (genvar s = 0; s < NumSelect; s++) begin : g_found
      assign found[s] = enough[1][s];
    end
  end
  for (genvar s = 0; s < NumSelect; s++) begin : g_rank
    if (NumSelect > 2) begin : g_capacity
      assign found[s] = count[1] > CountBits'(s);
    end
    always_comb begin
      index[s] = '0;
      for (int e = 0; e < Entries; e++)
      index[s] |= IndexBits'(e)
          & {IndexBits{available[e] && before_count[Leaves+e] == CountBits'(s)}};
    end
  end
  if (!(Entries > 0 && NumSelect > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_rank_select configuration");
  end
  if (!(IndexBits >= (Entries > 1 ? $clog2(Entries) : 1))) begin : g_invalid_config_1
    $error("Invalid rapt_rank_select configuration");
  end
endmodule
