// Adapt one 128-bit ALU operation to two different element widths, or expand
// 64/32/16-bit source slices for vzext/vsext.vf{2,4,8}.
// Widening consumes half a source row. Narrowing expands the shift counts
// to the wide lanes, then packs the low halves into one destination bank.
module rapt_vpu_resize_row (
    input logic [1:0] sew,
    input logic signed_a,
    input logic signed_b,
    input logic extend,
    input logic [1:0] extend_shift,
    input logic [1:0] extend_sub,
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

  wire [31:0] q32 = extend_sub[0] ? half_a[63:32] : half_a[31:0];
  wire [15:0] q16 = half_a[extend_sub*16+:16];
  logic [127:0] ext_vf4_8, ext_vf4_16, ext_vf8_8;
  for (genvar i = 0; i < 4; i++) begin : g_vf4_8
    wire [7:0] v8 = q32[8*i+:8];
    assign ext_vf4_8[32*i+:32] = {{24{signed_a && v8[7]}}, v8};
  end
  for (genvar i = 0; i < 2; i++) begin : g_vf4_16_vf8_8
    wire [15:0] v16 = q32[16*i+:16];
    wire [7:0] v8 = q16[8*i+:8];
    assign ext_vf4_16[64*i+:64] = {{48{signed_a && v16[15]}}, v16};
    assign ext_vf8_8[64*i+:64] = {{56{signed_a && v8[7]}}, v8};
  end

  wire [1:0] sew_clamped = sew == 2'd3 ? 2'd0 : sew;
  wire [127:0] vf4_out = (sew == 2'd0) ? ext_vf4_8 : ext_vf4_16;
  always_comb begin
    if (extend && extend_shift == 2'd3) wide_a = ext_vf8_8;
    else if (extend && extend_shift == 2'd2) wide_a = vf4_out;
    else wide_a = expanded_a[sew_clamped];
  end
  assign wide_b = extend ? 128'd0 : expanded_b[sew_clamped];
  assign narrow_result = compacted[sew_clamped];
endmodule
