// Adapt one 128-bit ALU operation to two different element widths.
// Widening consumes half a source row. Narrowing expands the shift counts
// to the wide lanes, then packs the low halves into one destination bank.
module rapt_vpu_resize_row (
    input logic [1:0] sew,
    input logic signed_a,
    input logic signed_b,
    input logic [63:0] half_a,
    input logic [63:0] half_b,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [127:0] result,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [127:0] wide_a,
    output logic [127:0] wide_b,
    output logic [63:0] narrow_result
);
  logic [2:0][127:0] expanded_a, expanded_b;
  logic [2:0][63:0] compacted;
  for (genvar s = 0; s < 3; s++) begin : g_sew
    localparam int Width = 8 << s;
    localparam int Count = 64 / Width;
    for (genvar i = 0; i < Count; i++) begin : g_lane
      localparam int Base = i * Width;
      wire [Width-1:0] a = half_a[Base+:Width];
      wire [Width-1:0] b = half_b[Base+:Width];
      assign expanded_a[s][2*Base+:2*Width] = {{Width{signed_a && a[Width-1]}}, a};
      assign expanded_b[s][2*Base+:2*Width] = {{Width{signed_b && b[Width-1]}}, b};
      assign compacted[s][Base+:Width] = result[2*Base+:Width];
    end
  end
  assign wide_a = expanded_a[sew == 2'd3 ? 2'd0 : sew];
  assign wide_b = expanded_b[sew == 2'd3 ? 2'd0 : sew];
  assign narrow_result = compacted[sew == 2'd3 ? 2'd0 : sew];
endmodule
