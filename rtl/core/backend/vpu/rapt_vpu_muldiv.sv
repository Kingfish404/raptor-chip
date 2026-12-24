`include "rapt_sva.svh"

// Shared vector integer multiply/divide core.
//   * Multiply (op[2] == 1): constant-time 2-stage pipelined 64-bit split-SIMD
//     multiplier (4x 33x33 + 4x 9x9 signed sub-multipliers), data-independent
//     latency for Zvkt, supporting both single-element scalar requests (full
//     128-bit product for vmul/vmulh*/vwmul*/vsmul) and packed 64-bit SIMD
//     launches with optional per-lane MAC (vmacc/vnmsac/vmadd/vnmsub).
//   * Divide (op[2] == 0): restoring divider with optional EarlyOut.
// Requests are already authorized; reset is not an architectural cancellation.
/* verilator lint_off DECLFILENAME */
module rapt_vpu_muldiv_core #(
    parameter bit EarlyOut = 1,
    /* verilator lint_off UNUSEDPARAM */
    parameter bit MultiplyEarlyOut = EarlyOut
    /* verilator lint_on UNUSEDPARAM */
) (
    input logic clock,
    input logic reset,
    input logic req_valid,
    output logic req_ready,
    input logic [2:0] op,
    input logic [1:0] sew,
    input logic [63:0] a,
    input logic [63:0] b,
    output logic rsp_valid,
    input logic rsp_ready,
    output logic [63:0] result,
    output logic [127:0] full_product,
    input logic simd_valid,
    input logic simd_stall,
    input logic [2:0] simd_op,
    input logic [1:0] simd_sew,
    input logic simd_widen,
    input logic simd_fraction,
    input logic [1:0] simd_vxrm,
    input logic simd_mac,
    input logic simd_sub,
    input logic [63:0] simd_a,
    input logic [63:0] simd_b,
    input logic [63:0] simd_addend,
    output logic simd_rsp_valid,
    output logic [7:0] simd_saturated,
    output logic [63:0] simd_result
);
  typedef enum logic [2:0] {
    IDLE,
    MUL_S1,
    MUL_S2,
    DIVIDE,
    DONE
  } state_t;
  state_t state;

  // ---------------- Divider state ----------------
  logic div_rem_q;
  logic [1:0] sew_q;
  logic [6:0] count_q, bits;
  logic [63:0] mask, mask_q_val, au, bu, amag, bmag, amag_aligned;
  logic sign_a, sign_b, aneg, bneg, negative_q, remainder_negative_q;
  logic [127:0] shift_reg_q, product_q;
  logic [63:0] op_b_q, quotient_next, remainder_next;
  logic [62:0] quotient_q;
  logic [64:0] trial;
  logic trial_ge;
  logic [63:0] magnitude_q;
  logic negate_q;
  // Correct the sign on the response side of the result register. This
  // keeps the final restoring subtraction off the negation carry chain.
  assign result = negate_q ? (-magnitude_q & mask_q_val) : magnitude_q;

  // ---------------- Pipelined split-SIMD multiplier ----------------
  logic m_launch, m_in_simd, m_in_mac, m_in_sub;
  logic [2:0] m_in_op;
  logic [1:0] m_in_sew;
  logic [63:0] m_in_a, m_in_b, m_in_addend;
  logic m_sext_a, m_sext_b;

  // Stage 0 (registered multiplier operands -> DSP AREG/BREG)
  logic m0_valid_q, m0_simd_q, m0_mac_q, m0_sub_q, m0_widen_q;
  logic [2:0] m0_op_q;
  logic [1:0] m0_sew_q;
  logic [63:0] m0_addend_q;
  logic signed [32:0] m0_ma0_q, m0_mb0_q, m0_ma1_q, m0_mb1_q;
  logic signed [32:0] m0_ma2_q, m0_mb2_q, m0_ma3_q, m0_mb3_q;
  logic signed [8:0] m0_sa4_q, m0_sb4_q, m0_sa5_q, m0_sb5_q;
  logic signed [8:0] m0_sa6_q, m0_sb6_q, m0_sa7_q, m0_sb7_q;

  logic signed [32:0] ma0_c, mb0_c, ma1_c, mb1_c, ma2_c, mb2_c, ma3_c, mb3_c;
  logic signed [8:0] sa4_c, sb4_c, sa5_c, sb5_c, sa6_c, sb6_c, sa7_c, sb7_c;

  // Stage 1 (registered sub-products -> DSP MREG/PREG)
  logic m1_valid_q, m1_simd_q, m1_mac_q, m1_sub_q, m1_widen_q;
  logic [2:0] m1_op_q;
  logic [1:0] m1_sew_q;
  logic [63:0] m1_addend_q;
  logic signed [65:0] p0_q, p1_q, p2_q, p3_q;
  logic [15:0] s4_q, s5_q, s6_q, s7_q;

  // Stage 2 (combinational combine + optional per-lane MAC)
  logic [127:0] full_128_c, scalar_full_c;
  logic [63:0] prod_word_c, mac_word_c, scalar_mul_res_c;

  function automatic logic [63:0] sew_mask(input logic [1:0] s);
    case (s)
      2'd0: sew_mask = 64'h0000_0000_0000_00ff;
      2'd1: sew_mask = 64'h0000_0000_0000_ffff;
      2'd2: sew_mask = 64'h0000_0000_ffff_ffff;
      default: sew_mask = 64'hffff_ffff_ffff_ffff;
    endcase
  endfunction

  assign full_product = product_q;
  assign req_ready = !reset && state == IDLE;
  assign rsp_valid = !reset && state == DONE;

  always_comb begin
    // Divider input preparation
    case (sew)
      2'd0: begin
        bits = 7'd8;
        sign_a = a[7];
        sign_b = b[7];
      end
      2'd1: begin
        bits = 7'd16;
        sign_a = a[15];
        sign_b = b[15];
      end
      2'd2: begin
        bits = 7'd32;
        sign_a = a[31];
        sign_b = b[31];
      end
      default: begin
        bits = 7'd64;
        sign_a = a[63];
        sign_b = b[63];
      end
    endcase
    mask = sew_mask(sew);
    mask_q_val = sew_mask(sew_q);
    au = a & mask;
    bu = b & mask;
    aneg = sign_a && (!op[2] && op[0]);
    bneg = sign_b && (!op[2] && op[0]);
    amag = (aneg ? -au : au) & mask;
    bmag = (bneg ? -bu : bu) & mask;
    case (sew)
      2'd0: amag_aligned = {amag[7:0], 56'b0};
      2'd1: amag_aligned = {amag[15:0], 48'b0};
      2'd2: amag_aligned = {amag[31:0], 32'b0};
      default: amag_aligned = amag;
    endcase

    trial = {shift_reg_q[127:64], shift_reg_q[63]};
    trial_ge = trial >= {1'b0, op_b_q};
    remainder_next = trial_ge ? 64'(trial - {1'b0, op_b_q}) : 64'(trial);
    quotient_next = {quotient_q[62:0], trial_ge};

    // Shared multiplier launch mux (SIMD and scalar never fire concurrently)
    m_launch = simd_valid || (req_valid && req_ready && op[2]);
    // A scalar start and a SIMD launch are mutually exclusive. Use the
    // registered scalar state for the DSP input mux. The SIMD grant can
    // arrive late from VRF arbitration and only qualifies pipeline capture.
    m_in_simd = !req_valid;
    m_in_op = m_in_simd ? simd_op : op;
    m_in_sew = m_in_simd ? simd_sew : sew;
    m_in_mac = m_in_simd && simd_mac;
    m_in_sub = m_in_simd && simd_sub;
    m_in_a = m_in_simd ? simd_a : a;
    m_in_b = m_in_simd ? simd_b : b;
    m_in_addend = m_in_simd ? simd_addend : 64'd0;
    m_sext_a = m_in_simd && simd_widen ? simd_op[1] : m_in_op inside {3'd6, 3'd7};
    m_sext_b = m_in_simd && simd_widen ? simd_op[0] : m_in_op == 3'd7;

    ma0_c = 33'sd0;
    mb0_c = 33'sd0;
    ma1_c = 33'sd0;
    mb1_c = 33'sd0;
    ma2_c = 33'sd0;
    mb2_c = 33'sd0;
    ma3_c = 33'sd0;
    mb3_c = 33'sd0;
    sa4_c = 9'sd0;
    sb4_c = 9'sd0;
    sa5_c = 9'sd0;
    sb5_c = 9'sd0;
    sa6_c = 9'sd0;
    sb6_c = 9'sd0;
    sa7_c = 9'sd0;
    sb7_c = 9'sd0;

    case (m_in_sew)
      2'd0: begin
        ma0_c = $signed({{25{m_sext_a && m_in_a[7]}}, m_in_a[7:0]});
        mb0_c = $signed({{25{m_sext_b && m_in_b[7]}}, m_in_b[7:0]});
        if (m_in_simd) begin
          ma1_c = $signed({{25{m_sext_a && m_in_a[15]}}, m_in_a[15:8]});
          mb1_c = $signed({{25{m_sext_b && m_in_b[15]}}, m_in_b[15:8]});
          ma2_c = $signed({{25{m_sext_a && m_in_a[23]}}, m_in_a[23:16]});
          mb2_c = $signed({{25{m_sext_b && m_in_b[23]}}, m_in_b[23:16]});
          ma3_c = $signed({{25{m_sext_a && m_in_a[31]}}, m_in_a[31:24]});
          mb3_c = $signed({{25{m_sext_b && m_in_b[31]}}, m_in_b[31:24]});
          sa4_c = $signed({m_sext_a && m_in_a[39], m_in_a[39:32]});
          sb4_c = $signed({m_sext_b && m_in_b[39], m_in_b[39:32]});
          sa5_c = $signed({m_sext_a && m_in_a[47], m_in_a[47:40]});
          sb5_c = $signed({m_sext_b && m_in_b[47], m_in_b[47:40]});
          sa6_c = $signed({m_sext_a && m_in_a[55], m_in_a[55:48]});
          sb6_c = $signed({m_sext_b && m_in_b[55], m_in_b[55:48]});
          sa7_c = $signed({m_sext_a && m_in_a[63], m_in_a[63:56]});
          sb7_c = $signed({m_sext_b && m_in_b[63], m_in_b[63:56]});
        end
      end
      2'd1: begin
        ma0_c = $signed({{17{m_sext_a && m_in_a[15]}}, m_in_a[15:0]});
        mb0_c = $signed({{17{m_sext_b && m_in_b[15]}}, m_in_b[15:0]});
        if (m_in_simd) begin
          ma1_c = $signed({{17{m_sext_a && m_in_a[31]}}, m_in_a[31:16]});
          mb1_c = $signed({{17{m_sext_b && m_in_b[31]}}, m_in_b[31:16]});
          ma2_c = $signed({{17{m_sext_a && m_in_a[47]}}, m_in_a[47:32]});
          mb2_c = $signed({{17{m_sext_b && m_in_b[47]}}, m_in_b[47:32]});
          ma3_c = $signed({{17{m_sext_a && m_in_a[63]}}, m_in_a[63:48]});
          mb3_c = $signed({{17{m_sext_b && m_in_b[63]}}, m_in_b[63:48]});
        end
      end
      2'd2: begin
        ma0_c = $signed({m_sext_a && m_in_a[31], m_in_a[31:0]});
        mb0_c = $signed({m_sext_b && m_in_b[31], m_in_b[31:0]});
        if (m_in_simd) begin
          ma1_c = $signed({m_sext_a && m_in_a[63], m_in_a[63:32]});
          mb1_c = $signed({m_sext_b && m_in_b[63], m_in_b[63:32]});
        end
      end
      default: begin
        ma0_c = $signed({1'b0, m_in_a[31:0]});
        mb0_c = $signed({1'b0, m_in_b[31:0]});
        ma1_c = $signed({m_sext_a && m_in_a[63], m_in_a[63:32]});
        mb1_c = $signed({1'b0, m_in_b[31:0]});
        ma2_c = $signed({1'b0, m_in_a[31:0]});
        mb2_c = $signed({m_sext_b && m_in_b[63], m_in_b[63:32]});
        ma3_c = $signed({m_sext_a && m_in_a[63], m_in_a[63:32]});
        mb3_c = $signed({m_sext_b && m_in_b[63], m_in_b[63:32]});
      end
    endcase

    // Stage 2: combine sub-products
    full_128_c = 128'($signed(p0_q))
        + ((128'($signed(p1_q)) + 128'($signed(p2_q))) << 32)
        + (128'($signed(p3_q)) << 64);
    scalar_full_c = (m1_sew_q == 2'd3) ? full_128_c : 128'($signed(p0_q));

    case (m1_sew_q)
      2'd0: begin
        prod_word_c[7:0]   = (m1_op_q == 3'd5) ? p0_q[7:0] : p0_q[15:8];
        prod_word_c[15:8]  = (m1_op_q == 3'd5) ? p1_q[7:0] : p1_q[15:8];
        prod_word_c[23:16] = (m1_op_q == 3'd5) ? p2_q[7:0] : p2_q[15:8];
        prod_word_c[31:24] = (m1_op_q == 3'd5) ? p3_q[7:0] : p3_q[15:8];
        prod_word_c[39:32] = (m1_op_q == 3'd5) ? s4_q[7:0] : s4_q[15:8];
        prod_word_c[47:40] = (m1_op_q == 3'd5) ? s5_q[7:0] : s5_q[15:8];
        prod_word_c[55:48] = (m1_op_q == 3'd5) ? s6_q[7:0] : s6_q[15:8];
        prod_word_c[63:56] = (m1_op_q == 3'd5) ? s7_q[7:0] : s7_q[15:8];
        scalar_mul_res_c   = {56'b0, prod_word_c[7:0]};
      end
      2'd1: begin
        prod_word_c[15:0]  = (m1_op_q == 3'd5) ? p0_q[15:0] : p0_q[31:16];
        prod_word_c[31:16] = (m1_op_q == 3'd5) ? p1_q[15:0] : p1_q[31:16];
        prod_word_c[47:32] = (m1_op_q == 3'd5) ? p2_q[15:0] : p2_q[31:16];
        prod_word_c[63:48] = (m1_op_q == 3'd5) ? p3_q[15:0] : p3_q[31:16];
        scalar_mul_res_c   = {48'b0, prod_word_c[15:0]};
      end
      2'd2: begin
        prod_word_c[31:0]  = (m1_op_q == 3'd5) ? p0_q[31:0] : p0_q[63:32];
        prod_word_c[63:32] = (m1_op_q == 3'd5) ? p1_q[31:0] : p1_q[63:32];
        scalar_mul_res_c   = {32'b0, prod_word_c[31:0]};
      end
      default: begin
        prod_word_c      = (m1_op_q == 3'd5) ? full_128_c[63:0] : full_128_c[127:64];
        scalar_mul_res_c = prod_word_c;
      end
    endcase

    // One narrow 32-bit source slice produces one full 64-bit result word.
    // Select the complete existing sub-products before the destination-width MAC.
    if (m1_widen_q) begin
      case (m1_sew_q)
        2'd0: prod_word_c = {p3_q[15:0], p2_q[15:0], p1_q[15:0], p0_q[15:0]};
        2'd1: prod_word_c = {p1_q[31:0], p0_q[31:0]};
        default: prod_word_c = p0_q[63:0];
      endcase
    end
  end

  // A guard bit below each byte controls carry across SEW boundaries. Within
  // a lane 1+0 propagates the incoming carry. At the start of a lane 0+0
  // kills it for addition, or 1+1 supplies the carry-in for subtraction.
  logic [71:0] mac_left, mac_right;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [71:0] mac_sum = mac_left + mac_right;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [1:0] mac_size = m1_sew_q + 2'(m1_widen_q);
  for (genvar i = 0; i < 8; i++) begin : g_mac_byte
    wire first = i == 0 || mac_size == 0 || (i % 2 == 0 && mac_size == 1)
        || (i % 4 == 0 && mac_size == 2);
    wire [7:0] product = prod_word_c[i*8+:8] ^ {8{m1_sub_q}};
    assign mac_left[i*9+:9] = {m1_addend_q[i*8+:8], !first || m1_sub_q};
    assign mac_right[i*9+:9] = {product, first && m1_sub_q};
    assign mac_word_c[i*8+:8] = m1_mac_q ? mac_sum[i*9+1+:8] : prod_word_c[i*8+:8];
  end

  // Fractional products reuse the registered signed sub-products. The
  // command and rounding mode are stable until both halves have drained.
  // Only min * min can exceed the representable fractional range.
  logic [3:0][127:0] products;
  assign products[0] = {s7_q, s6_q, s5_q, s4_q, p3_q[15:0], p2_q[15:0], p1_q[15:0], p0_q[15:0]};
  assign products[1] = {p3_q[31:0], p2_q[31:0], p1_q[31:0], p0_q[31:0]};
  assign products[2] = {p1_q[63:0], p0_q[63:0]};
  assign products[3] = full_128_c;
  logic [3:0][63:0] fraction;
  logic [3:0][7:0] saturation;
  for (genvar s = 0; s < 4; s++) begin : g_fraction
    localparam int Width = 8 << s;
    localparam int Lanes = 64 / Width;
    for (genvar i = 0; i < Lanes; i++) begin : g_lane
      wire [2*Width-1:0] prod = products[s][2*Width*i+:2*Width];
      wire [Width-1:0] base = prod[2*Width-2:Width-1];
      wire half = prod[Width-2];
      wire sticky = |prod[Width-3:0];
      logic increment;
      always_comb begin
        case (simd_vxrm)
          0: increment = half;
          1: increment = half && (sticky || base[0]);
          2: increment = 1'b0;
          default: increment = (half || sticky) && !base[0];
        endcase
      end
      assign saturation[s][i] = !prod[2*Width-1] && base[Width-1];
      assign fraction[s][Width*i+:Width] = saturation[s][i]
          ? {1'b0, {(Width-1){1'b1}}} : base + Width'(increment);
    end
    if (Lanes < 8) begin : g_unused
      assign saturation[s][7:Lanes] = '0;
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= IDLE;
      negate_q <= 1'b0;
      simd_saturated <= '0;
      div_rem_q <= 1'b0;
      sew_q <= 2'd0;
      count_q <= 7'd0;
      negative_q <= 1'b0;
      remainder_negative_q <= 1'b0;
      shift_reg_q <= 128'd0;
      product_q <= 128'd0;
      op_b_q <= 64'd0;
      quotient_q <= 63'd0;
      magnitude_q <= 64'd0;
      m0_valid_q <= 1'b0;
      m0_simd_q <= 1'b0;
      m0_widen_q <= 1'b0;
      m0_mac_q <= 1'b0;
      m0_sub_q <= 1'b0;
      m0_op_q <= 3'd0;
      m0_sew_q <= 2'd0;
      m0_addend_q <= 64'd0;
      m0_ma0_q <= 33'sd0;
      m0_mb0_q <= 33'sd0;
      m0_ma1_q <= 33'sd0;
      m0_mb1_q <= 33'sd0;
      m0_ma2_q <= 33'sd0;
      m0_mb2_q <= 33'sd0;
      m0_ma3_q <= 33'sd0;
      m0_mb3_q <= 33'sd0;
      m0_sa4_q <= 9'sd0;
      m0_sb4_q <= 9'sd0;
      m0_sa5_q <= 9'sd0;
      m0_sb5_q <= 9'sd0;
      m0_sa6_q <= 9'sd0;
      m0_sb6_q <= 9'sd0;
      m0_sa7_q <= 9'sd0;
      m0_sb7_q <= 9'sd0;
      m1_valid_q <= 1'b0;
      m1_simd_q <= 1'b0;
      m1_widen_q <= 1'b0;
      m1_mac_q <= 1'b0;
      m1_sub_q <= 1'b0;
      m1_op_q <= 3'd0;
      m1_sew_q <= 2'd0;
      m1_addend_q <= 64'd0;
      p0_q <= 66'sd0;
      p1_q <= 66'sd0;
      p2_q <= 66'sd0;
      p3_q <= 66'sd0;
      s4_q <= 16'd0;
      s5_q <= 16'd0;
      s6_q <= 16'd0;
      s7_q <= 16'd0;
      simd_rsp_valid <= 1'b0;
      simd_result <= 64'd0;
    end else if (!simd_stall) begin
      // A blocked high word holds both in-flight stages and the output.
      // Scalar and SIMD requests are mutually exclusive.
      m0_valid_q <= m_launch;
      if (m_launch) begin
        m0_simd_q <= m_in_simd;
        m0_widen_q <= m_in_simd && simd_widen;
        m0_mac_q <= m_in_mac;
        m0_sub_q <= m_in_sub;
        m0_op_q <= m_in_op;
        m0_sew_q <= m_in_sew;
        m0_addend_q <= m_in_addend;
        m0_ma0_q <= ma0_c;
        m0_mb0_q <= mb0_c;
        m0_ma1_q <= ma1_c;
        m0_mb1_q <= mb1_c;
        m0_ma2_q <= ma2_c;
        m0_mb2_q <= mb2_c;
        m0_ma3_q <= ma3_c;
        m0_mb3_q <= mb3_c;
        m0_sa4_q <= sa4_c;
        m0_sb4_q <= sb4_c;
        m0_sa5_q <= sa5_c;
        m0_sb5_q <= sb5_c;
        m0_sa6_q <= sa6_c;
        m0_sb6_q <= sb6_c;
        m0_sa7_q <= sa7_c;
        m0_sb7_q <= sb7_c;
      end

      m1_valid_q <= m0_valid_q;
      if (m0_valid_q) begin
        m1_simd_q <= m0_simd_q;
        m1_widen_q <= m0_widen_q;
        m1_mac_q <= m0_mac_q;
        m1_sub_q <= m0_sub_q;
        m1_op_q <= m0_op_q;
        m1_sew_q <= m0_sew_q;
        m1_addend_q <= m0_addend_q;
        p0_q <= m0_ma0_q * m0_mb0_q;
        p1_q <= m0_ma1_q * m0_mb1_q;
        p2_q <= m0_ma2_q * m0_mb2_q;
        p3_q <= m0_ma3_q * m0_mb3_q;
        s4_q <= 16'(m0_sa4_q * m0_sb4_q);
        s5_q <= 16'(m0_sa5_q * m0_sb5_q);
        s6_q <= 16'(m0_sa6_q * m0_sb6_q);
        s7_q <= 16'(m0_sa7_q * m0_sb7_q);
      end

      simd_rsp_valid <= m1_valid_q && m1_simd_q;
      if (m1_valid_q && m1_simd_q) begin
        simd_result <= simd_fraction ? fraction[m1_sew_q] : mac_word_c;
        simd_saturated <= saturation[m1_sew_q];
      end

      // Scalar request/response + divider FSM
      case (state)
        IDLE:
        if (req_valid && req_ready) begin
          negate_q <= 1'b0;
          div_rem_q <= op[1];
          sew_q <= sew;
          count_q <= bits;
          product_q <= 128'd0;
          negative_q <= aneg ^ bneg;
          remainder_negative_q <= aneg;
          if (op[2]) begin
            state <= MUL_S1;
          end else if (bu == 64'd0) begin
            magnitude_q <= op[1] ? au : mask;
            state <= DONE;
          end else if (EarlyOut && amag < bmag) begin
            magnitude_q <= op[1] ? au : 64'd0;
            state <= DONE;
          end else if (EarlyOut && bmag == 64'd1) begin
            magnitude_q <= op[1] ? 64'd0 : ((aneg ^ bneg ? -amag : amag) & mask);
            state <= DONE;
          end else begin
            op_b_q <= bmag;
            shift_reg_q <= {64'd0, amag_aligned};
            quotient_q <= 63'd0;
            state <= DIVIDE;
          end
        end
        MUL_S1: state <= MUL_S2;
        MUL_S2: begin
          product_q <= scalar_full_c;
          magnitude_q <= scalar_mul_res_c;
          state <= DONE;
        end
        DIVIDE: begin
          shift_reg_q <= {remainder_next, shift_reg_q[62:0], 1'b0};
          quotient_q <= quotient_next[62:0];
          count_q <= count_q - 7'd1;
          if (count_q == 7'd1) begin
            negate_q <= div_rem_q ? remainder_negative_q : negative_q;
            magnitude_q <= (div_rem_q ? remainder_next : quotient_next) & mask_q_val;
            state <= DONE;
          end
        end
        DONE: if (rsp_valid && rsp_ready) state <= IDLE;
        default: state <= IDLE;
      endcase
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, VPU_MUL_DISTINCT_PORTS, simd_valid, !req_valid)
  `RAPT_SVA_NEXT(clock, reset, VPU_MUL_SIMD_HOLD, simd_stall, simd_rsp_valid && $stable
                 ({simd_result, simd_saturated}))
  `RAPT_SVA_NEXT(clock, reset, VPU_MULDIV_RESULT_HOLD, rsp_valid && !rsp_ready,
                 rsp_valid && $stable({result, full_product}))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MULDIV_COUNT, state == DIVIDE,
                  count_q >= 7'd1 && count_q <= 7'd64)
endmodule
/* verilator lint_on DECLFILENAME */

// Standalone compatibility wrapper around rapt_vpu_muldiv_core.
module rapt_vpu_muldiv #(
    parameter bit EarlyOut = 1,
    parameter bit MultiplyEarlyOut = EarlyOut
) (
    input logic clock,
    input logic reset,
    input logic req_valid,
    output logic req_ready,
    input logic [2:0] op,
    input logic [1:0] sew,
    input logic [63:0] a,
    input logic [63:0] b,
    output logic rsp_valid,
    input logic rsp_ready,
    output logic [63:0] result,
    output logic [127:0] full_product
);
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0] unused_simd_saturated;
  logic unused_simd_rsp_valid;
  logic [63:0] unused_simd_result;
  /* verilator lint_on UNUSEDSIGNAL */
  rapt_vpu_muldiv_core #(
      .EarlyOut(EarlyOut),
      .MultiplyEarlyOut(MultiplyEarlyOut)
  ) u_core (
      .clock(clock),
      .reset(reset),
      .req_valid(req_valid),
      .req_ready(req_ready),
      .op(op),
      .sew(sew),
      .a(a),
      .b(b),
      .rsp_valid(rsp_valid),
      .rsp_ready(rsp_ready),
      .result(result),
      .full_product(full_product),
      .simd_valid(1'b0),
      .simd_stall(1'b0),
      .simd_op(3'd0),
      .simd_sew(2'd0),
      .simd_widen(1'b0),
      .simd_fraction(1'b0),
      .simd_vxrm(2'b00),
      .simd_saturated(unused_simd_saturated),
      .simd_mac(1'b0),
      .simd_sub(1'b0),
      .simd_a(64'd0),
      .simd_b(64'd0),
      .simd_addend(64'd0),
      .simd_rsp_valid(unused_simd_rsp_valid),
      .simd_result(unused_simd_result)
  );
endmodule
