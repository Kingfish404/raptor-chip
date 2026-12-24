// Hold the request and both pixels stable through the cycle with done_o high.
// A swizzle takes one cycle. SRC_OVER reuses two small products across channels.
module rapt_2d_blitter_pixel (
    input logic clk,
    input logic reset,
    input logic valid_i,
    input logic blend_i,
    input logic premul_i,
    input logic [7:0] alpha_i,
    input logic [2:0] src_fmt_i,
    input logic [1:0] dst_fmt_i,
    input logic second_i,
    input logic [31:0] src_i,
    input logic [31:0] dst_i,
    output logic done_o,
    output logic [31:0] pixel_o
);
  // The format name runs from bit 31 to bit 0. Swap before moving alpha on pack.
  function automatic logic [31:0] unpack_rgb(input logic [31:0] p, input logic [1:0] fmt);
    logic [31:0] argb;
    argb = fmt[1] ? {p[7:0], p[31:8]} : p;
    if (^fmt) return {argb[31:24], argb[7:0], argb[15:8], argb[23:16]};
    return argb;
  endfunction

  function automatic logic [31:0] pack_rgb(input logic [31:0] argb, input logic [1:0] fmt);
    logic [31:0] p;
    p = (^fmt) ? {argb[31:24], argb[7:0], argb[15:8], argb[23:16]} : argb;
    if (fmt[1]) return {p[23:0], p[31:24]};
    return p;
  endfunction

  function automatic logic [7:0] clip(input logic signed [18:0] v);
    if (v[18]) return 8'd0;
    if (|v[17:16]) return 8'd255;
    return 8'(v >> 8);
  endfunction

  // Limited-range BT.601, Y0 U Y1 V in ascending byte addresses.
  wire [7:0] y = second_i ? src_i[23:16] : src_i[7:0];
  wire signed [8:0] c = $signed({1'b0, y}) - 9'sd16;
  wire signed [8:0] d = $signed({1'b0, src_i[15:8]}) - 9'sd128;
  wire signed [8:0] e = $signed({1'b0, src_i[31:24]}) - 9'sd128;
  wire signed [18:0] luma = 19'sd298 * c + 19'sd128;
  wire [7:0] red = clip(luma + 19'sd409 * e);
  wire [7:0] green = clip(luma - 19'sd100 * d - 19'sd208 * e);
  wire [7:0] blue = clip(luma + 19'sd516 * d);
  wire [31:0] src = src_fmt_i[2] ? {8'hff, red, green, blue} : unpack_rgb(src_i, src_fmt_i[1:0]);

  typedef enum logic [2:0] {
    Start,
    Blue,
    Green,
    Red,
    Alpha
  } phase_t;
  phase_t phase_q;
  logic [31:0] src_q, dst_q;
  logic [23:0] rgb_q;
  logic [7:0] coverage_q;

  // First compute coverage = As * const_alpha / 255. Treat alpha as a
  // straight channel of 255. The destination is always premultiplied.
  wire start = phase_q == Start;
  wire [7:0] source = start ? src[31:24] : phase_q == Alpha ? 8'hff : src_q[7:0];
  wire [7:0] weight = start || (premul_i && phase_q != Alpha) ? alpha_i : coverage_q;
  wire [7:0] inverse = ~coverage_q;
  wire [15:0] background = start ? 16'd0 : dst_q[7:0] * inverse;
  wire [16:0] sum = source * weight + background;
  // Exact division for 0..65025, with saturation for malformed premultiplied input.
  wire [8:0] scaled = 9'((sum + 17'd1 + 17'(sum[16:8])) >> 8);
  wire [7:0] channel = scaled[8] ? 8'hff : scaled[7:0];

  assign done_o = valid_i && (!blend_i || phase_q == Alpha);
  assign pixel_o = pack_rgb(blend_i ? {channel, rgb_q} : src, dst_fmt_i);

  always_ff @(posedge clk) begin
    if (reset || !valid_i || !blend_i) begin
      phase_q <= Start;
    end else if (start) begin
      coverage_q <= channel;
      src_q <= src;
      dst_q <= unpack_rgb(dst_i, dst_fmt_i);
      phase_q <= Blue;
    end else begin
      src_q <= src_q >> 8;
      dst_q <= dst_q >> 8;
      rgb_q <= {channel, rgb_q[23:8]};
      case (phase_q)
        Blue: phase_q <= Green;
        Green: phase_q <= Red;
        Red: phase_q <= Alpha;
        default: phase_q <= Start;
      endcase
    end
  end
endmodule
