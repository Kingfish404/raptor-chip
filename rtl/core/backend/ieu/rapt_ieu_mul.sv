`include "rapt.svh"

module rapt_ieu_mul #(
    parameter int XLEN = `RAPT_XLEN,
    parameter unsigned TAG_W = 1,
    parameter bit UseDsp = `RAPT_FPGA_DSP
) (
    input clock,
    input reset,
    input flush,
    // A tag may be reused on the next edge: cancellation clears all valid
    // owners here and suppresses a same-cycle output for that tag.
    input logic [(1 << TAG_W)-1:0] cancel_tags,
    input [XLEN-1:0] in_a,
    input [XLEN-1:0] in_b,
    input [5:0] in_op,
    input in_word,  // RV64 W-variant: operate on lower 32 bits, sign-extend result
    input [TAG_W-1:0] in_tag,
    input in_valid,
    output logic in_ready,
    output logic div_ready,
    output logic [XLEN-1:0] out_r,
    output logic [TAG_W-1:0] out_tag,
    output logic out_valid
);

`ifndef RAPT_M_FAST
  if (1'b1) begin : g_requires_fast_mul
    $error("rapt_ieu_mul requires RAPT_M_FAST; the serial fallback is unsupported");
  end
`endif

  // Requires RAPT_M_FAST: pipelined MUL + iterative DIV/REM.
  //   MUL/MULH/MULHSU/MULHU: fully pipelined (2-cycle latency, 1/cycle throughput)
  //   DIV/DIVU/REM/REMU: quotient-span normalized parallel radix-8 (3 bits/cycle)
  //   restoring divider. One normalization cycle early-outs b==0, |b|==1, and
  //   |a|<|b|, and otherwise skips leading zero quotient bits to run
  //   ceil((clz(|b|) - clz(|a|) + 1) / 3) uniform 3-bit iterations (folded
  //   finish for positive/unsigned results; one negate cycle if signed
  //   negation is needed).
  //
  // MUL results always retire at stage two. The divider holds its result
  // across a collision. If both MUL stages are full it reserves a writeback
  // cycle by leaving one launch slot empty.

  // ---------------- DIV path (serial) ----------------
  localparam int DivLog2W = $clog2(XLEN);
  // For |b| >= 2, quotient span <= XLEN - 1; round up to a multiple of 3.
  localparam int DivPadW = ((XLEN + 1) / 3) * 3;
  localparam int DivNumW = (DivPadW > XLEN) ? DivPadW : XLEN;
  localparam int DivMaxIters = DivPadW / 3;
  localparam int DivCntW = $clog2(DivMaxIters);

  logic [XLEN-1:0] div_s1, div_s2;
  logic [        5:0] div_op;
  logic               div_word;
  logic [  TAG_W-1:0] div_tag;

  logic [   XLEN-1:0] div_quotient;
  logic [   XLEN-1:0] div_rem;
  logic [   XLEN-1:0] div_divisor;
  logic [   XLEN+1:0] div_d3;
  logic [   XLEN+2:0] div_d5;
  logic [   XLEN+2:0] div_d7;
  logic [DivNumW-1:0] div_dividend_shifted;
  logic [DivCntW-1:0] div_counter;
  logic [        1:0] div_sign;
  logic               div_active;
  logic               div_norm;
  logic               div_neg_pend;

  // Balanced binary-tree MSB index for nonzero XLEN-bit operands (0..XLEN-1).
  wire div_a_nz[2*XLEN];
  wire [DivLog2W-1:0] div_a_msb[2*XLEN];
  wire div_b_nz[2*XLEN];
  wire [DivLog2W-1:0] div_b_msb[2*XLEN];
  for (genvar i = 0; i < XLEN; i++) begin : g_div_msb_leaf
    assign div_a_nz[XLEN+i]  = div_dividend_shifted[i];
    assign div_a_msb[XLEN+i] = DivLog2W'(i);
    assign div_b_nz[XLEN+i]  = div_divisor[i];
    assign div_b_msb[XLEN+i] = DivLog2W'(i);
  end
  for (genvar n = 1; n < XLEN; n++) begin : g_div_msb_node
    assign div_a_nz[n]  = div_a_nz[2*n] || div_a_nz[2*n+1];
    assign div_a_msb[n] = div_a_nz[2*n+1] ? div_a_msb[2*n+1] : div_a_msb[2*n];
    assign div_b_nz[n]  = div_b_nz[2*n] || div_b_nz[2*n+1];
    assign div_b_msb[n] = div_b_nz[2*n+1] ? div_b_msb[2*n+1] : div_b_msb[2*n];
  end

  wire div_early_zero = (div_s2 == '0);
  wire div_early_one = (div_divisor == XLEN'(1));
  wire div_early_lt = (div_dividend_shifted[XLEN-1:0] < div_divisor);
  wire div_early_done = div_early_zero || div_early_one || div_early_lt;

  // Quotient span = clz(|b|) - clz(|a|) = msb(|a|) - msb(|b|) in [0, XLEN-2]
  // whenever |a| >= |b| >= 2. Round (span + 1) up to a multiple of 3.
  wire [DivLog2W-1:0] div_span = div_a_msb[1] - div_b_msb[1];
  logic [DivCntW-1:0] div_norm_iters;
  logic [DivLog2W:0] div_norm_bits;
  always_comb begin
    div_norm_iters = '0;
    for (int g = 0; g < DivMaxIters; g++) begin
      if (int'(div_span) >= 3 * g) div_norm_iters = DivCntW'(g);
    end
    div_norm_bits = ((DivLog2W + 1)'(div_norm_iters) << 1)
        + (DivLog2W + 1)'(div_norm_iters) + (DivLog2W + 1)'(3);
  end

  logic [XLEN-1:0] div_norm_rem;
  logic [DivNumW-1:0] div_norm_num;
  assign div_norm_rem = (int'(div_norm_bits) >= XLEN) ? '0
      : (div_dividend_shifted[XLEN-1:0] >> div_norm_bits);
  assign div_norm_num = div_dividend_shifted << ((DivLog2W + 1)'(DivNumW) - div_norm_bits);

  logic [XLEN-1:0] div_early_q_one;
  assign div_early_q_one = div_sign[0] ? -div_s1 : div_s1;
  logic [XLEN-1:0] div_early_res;
  always_comb begin
    div_early_res = '0;
    unique case (div_op)
      `RAPT_ALU_DIV___: begin
        if (div_early_zero) div_early_res = ~'0;
        else if (div_early_one)
          div_early_res = (XLEN > 32 && div_word)
              ? {{XLEN - 32{div_early_q_one[31]}}, div_early_q_one[31:0]} : div_early_q_one;
        else div_early_res = '0;
      end
      `RAPT_ALU_DIVU__: begin
        if (div_early_zero) div_early_res = ~'0;
        else if (div_early_one)
          div_early_res = (XLEN > 32 && div_word)
              ? {{XLEN - 32{div_s1[31]}}, div_s1[31:0]} : div_s1;
        else div_early_res = '0;
      end
      `RAPT_ALU_REM___, `RAPT_ALU_REMU__: begin
        if (div_early_zero || div_early_lt)
          div_early_res = (XLEN > 32 && div_word)
              ? {{XLEN - 32{div_s1[31]}}, div_s1[31:0]} : div_s1;
        else div_early_res = '0;
      end
      default: div_early_res = '0;
    endcase
  end

  // Parallel radix-8 (3 bits/cycle) restoring step: one carry chain.
  logic [XLEN+2:0] div_r_shift3;
  logic [XLEN+3:0] div_sub1, div_sub2, div_sub3, div_sub4, div_sub5, div_sub6, div_sub7;
  logic [2:0] div_q_step;
  logic [XLEN-1:0] div_r_step;
  assign div_r_shift3 = {div_rem, div_dividend_shifted[DivNumW-1-:3]};
  assign div_sub1 = {1'b0, div_r_shift3} - {4'b0, div_divisor};
  assign div_sub2 = {1'b0, div_r_shift3} - {3'b0, div_divisor, 1'b0};
  assign div_sub3 = {1'b0, div_r_shift3} - {2'b0, div_d3};
  assign div_sub4 = {1'b0, div_r_shift3} - {2'b0, div_divisor, 2'b0};
  assign div_sub5 = {1'b0, div_r_shift3} - {1'b0, div_d5};
  assign div_sub6 = {1'b0, div_r_shift3} - {1'b0, div_d3, 1'b0};
  assign div_sub7 = {1'b0, div_r_shift3} - {1'b0, div_d7};
  always_comb begin
    if (!div_sub7[XLEN+3]) begin
      div_q_step = 3'd7;
      div_r_step = div_sub7[XLEN-1:0];
    end else if (!div_sub6[XLEN+3]) begin
      div_q_step = 3'd6;
      div_r_step = div_sub6[XLEN-1:0];
    end else if (!div_sub5[XLEN+3]) begin
      div_q_step = 3'd5;
      div_r_step = div_sub5[XLEN-1:0];
    end else if (!div_sub4[XLEN+3]) begin
      div_q_step = 3'd4;
      div_r_step = div_sub4[XLEN-1:0];
    end else if (!div_sub3[XLEN+3]) begin
      div_q_step = 3'd3;
      div_r_step = div_sub3[XLEN-1:0];
    end else if (!div_sub2[XLEN+3]) begin
      div_q_step = 3'd2;
      div_r_step = div_sub2[XLEN-1:0];
    end else if (!div_sub1[XLEN+3]) begin
      div_q_step = 3'd1;
      div_r_step = div_sub1[XLEN-1:0];
    end else begin
      div_q_step = 3'd0;
      div_r_step = div_r_shift3[XLEN-1:0];
    end
  end

  logic [XLEN-1:0] div_q_next;
  assign div_q_next = {div_quotient[XLEN-4:0], div_q_step};

  // Emit positive / unsigned results directly on the final iteration without
  // chaining a 64-bit negate after the radix-8 subtract; spend one clean
  // registered negate cycle only when a signed result needs sign inversion.
  wire div_need_neg = (div_op == `RAPT_ALU_DIV___ && (div_sign[1] != div_sign[0]))
      || (div_op == `RAPT_ALU_REM___ && div_sign[1]);

  logic [XLEN-1:0] div_pos_raw, div_pos_res;
  assign div_pos_raw = (div_op == `RAPT_ALU_DIV___ || div_op == `RAPT_ALU_DIVU__)
      ? div_q_next : div_r_step;
  assign div_pos_res = (XLEN > 32 && div_word)
      ? {{XLEN - 32{div_pos_raw[31]}}, div_pos_raw[31:0]} : div_pos_raw;

  logic [XLEN-1:0] div_neg_raw, div_neg_res;
  assign div_neg_raw = (div_op == `RAPT_ALU_DIV___) ? -div_quotient : -div_rem;
  assign div_neg_res = (XLEN > 32 && div_word)
      ? {{XLEN - 32{div_neg_raw[31]}}, div_neg_raw[31:0]} : div_neg_raw;

  logic signed_div;
  assign signed_div = (in_op == `RAPT_ALU_DIV___ || in_op == `RAPT_ALU_REM___);
  logic [XLEN-1:0] div_input_a, div_input_b;
  always_comb begin
    div_input_a = in_a;
    div_input_b = in_b;
    if (in_word && XLEN > 32) begin
      if (signed_div) begin
        div_input_a = {{XLEN - 32{in_a[31]}}, in_a[31:0]};
        div_input_b = {{XLEN - 32{in_b[31]}}, in_b[31:0]};
      end else begin
        div_input_a = {{XLEN - 32{1'b0}}, in_a[31:0]};
        div_input_b = {{XLEN - 32{1'b0}}, in_b[31:0]};
      end
    end
  end
  logic [XLEN-1:0] abs_a, abs_b;
  assign abs_a = (signed_div && div_input_a[XLEN-1]) ? -div_input_a : div_input_a;
  assign abs_b = (signed_div && div_input_b[XLEN-1]) ? -div_input_b : div_input_b;

  logic in_is_div;
  assign in_is_div = (in_op == `RAPT_ALU_DIV___ || in_op ==
      `RAPT_ALU_DIVU__
      || in_op == `RAPT_ALU_REM___ || in_op == `RAPT_ALU_REMU__);

  // DIV result register (held until the shared writeback port is available)
  logic [ XLEN-1:0] div_out_r;
  logic [TAG_W-1:0] div_out_tag;
  logic             div_out_valid;

  // ---------------- MUL path (pipelined) ----------------
  // Stage 1: operand latch
  logic [XLEN-1:0] m1_s1, m1_s2;
  logic [       5:0] m1_op;
  logic              m1_clmul_rev;
  logic              m1_word;
  logic [ TAG_W-1:0] m1_tag;
  logic              m1_v;

  // Stage 2: registered combinational result
  logic [  XLEN-1:0] m2_r;
  logic [ TAG_W-1:0] m2_tag;
  logic              m2_v;

  // Single shared (XLEN+1)x(XLEN+1) signed multiplier. Operand sign-extension
  // bit is op-dependent so MUL/MULH/MULHSU/MULHU all reuse the same datapath:
  //   * MUL  : low XLEN bits -- sign-extension irrelevant
  //   * MULH : signed   x signed   -- both extended with sign bit
  //   * MULHSU: signed  x unsigned -- only s1 extended
  //   * MULHU: unsigned x unsigned -- neither extended
  // Replaces three independent 2*XLEN-wide multipliers (only one was ever
  // used per cycle) with one 2*(XLEN+1)-wide signed multiplier.
  logic              m1_sext_a;
  logic              m1_sext_b;
  always_comb begin
    unique case (m1_op)
      `RAPT_ALU_MULH__: begin
        m1_sext_a = 1'b1;
        m1_sext_b = 1'b1;
      end
      `RAPT_ALU_MULHSU: begin
        m1_sext_a = 1'b1;
        m1_sext_b = 1'b0;
      end
      `RAPT_ALU_MULHU_: begin
        m1_sext_a = 1'b0;
        m1_sext_b = 1'b0;
      end
      // MUL (and any default) -- low product is sign-agnostic.
      default: begin
        m1_sext_a = 1'b0;
        m1_sext_b = 1'b0;
      end
    endcase
  end

  logic signed [XLEN:0]     mul_ext_a;
  logic signed [XLEN:0]     mul_ext_b;
  // Select FPGA mapping independently of the arithmetic and valid/tag stages.
  // Both implementations retain the same two-edge acceptance-to-result path.
  /* verilator lint_off UNUSEDSIGNAL */
  logic signed [2*XLEN+1:0] mul_full;
  /* verilator lint_on UNUSEDSIGNAL */
  assign mul_ext_a = $signed({m1_sext_a & m1_s1[XLEN-1], m1_s1});
  assign mul_ext_b = $signed({m1_sext_b & m1_s2[XLEN-1], m1_s2});
  if (UseDsp) begin : g_dsp
    wire signed [2*XLEN+1:0] product;
    assign product = mul_ext_a * mul_ext_b;
    assign mul_full = product;
  end else begin : g_fabric
    wire signed [2*XLEN+1:0] product;
    assign product = mul_ext_a * mul_ext_b;
    assign mul_full = product;
  end

  // Half-width XLEN-bit polynomial XOR tree for Zbc CLMUL/CLMULH/CLMULR:
  //   CLMULR(a, b) = rev(CLMUL(rev(a), rev(b)))
  //   CLMULH(a, b) = CLMULR(a, b) >> 1
  // Halves partial-product AND/XOR count vs a full 2*XLEN tree while keeping
  // m1_s1/m1_s2 untouched for DSP AREG/BREG packing.
  logic [XLEN-1:0] clmul_a, clmul_b, clmul_rev_out;
  always_comb begin
    for (int i = 0; i < XLEN; i++) begin
      clmul_a[i] = m1_clmul_rev ? m1_s1[XLEN-1-i] : m1_s1[i];
      clmul_b[i] = m1_clmul_rev ? m1_s2[XLEN-1-i] : m1_s2[i];
    end
  end

  localparam int ClmulLeaves = 1 << $clog2(XLEN);
  wire [XLEN-1:0] clmul_tree[2*ClmulLeaves];
  for (genvar bit_idx = 0; bit_idx < ClmulLeaves; bit_idx++) begin : g_clmul_leaf
    if (bit_idx < XLEN) begin : g_bit
      assign clmul_tree[ClmulLeaves+bit_idx] = {XLEN{clmul_b[bit_idx]}} & (clmul_a << bit_idx);
    end else begin : g_pad
      assign clmul_tree[ClmulLeaves+bit_idx] = '0;
    end
  end
  for (genvar node = 1; node < ClmulLeaves; node++) begin : g_clmul_xor
    assign clmul_tree[node] = clmul_tree[2*node] ^ clmul_tree[2*node+1];
  end

  always_comb begin
    for (int i = 0; i < XLEN; i++) begin
      clmul_rev_out[i] = clmul_tree[1][XLEN-1-i];
    end
  end

  logic [XLEN-1:0] mul_r_comb;
  always_comb begin
    unique case (m1_op)
      // verilog_format: off
      `RAPT_ALU_MUL___: begin
          if (m1_word && XLEN > 32) begin
            // RV64 MULW: 32-bit low product, sign-extended to XLEN.
            mul_r_comb = {{XLEN-32{mul_full[31]}}, mul_full[31:0]};
          end else begin
            mul_r_comb = mul_full[XLEN-1:0];
          end
        end
      `RAPT_ALU_MULH__,
      `RAPT_ALU_MULHSU,
      `RAPT_ALU_MULHU_: begin mul_r_comb = mul_full[2*XLEN-1:XLEN]; end
      `RAPT_ALU_CLMUL:  begin mul_r_comb = clmul_tree[1]; end
      `RAPT_ALU_CLMULH: begin mul_r_comb = {1'b0, clmul_rev_out[XLEN-1:1]}; end
      `RAPT_ALU_CLMULR: begin mul_r_comb = clmul_rev_out; end
               default: begin mul_r_comb = '0; end
      // verilog_format: on
    endcase
  end

  assign div_ready = !div_active && (!div_out_valid || !m2_v);
  assign in_ready = in_is_div ? div_ready : !(div_out_valid && m1_v && m2_v);

  logic accept_mul, accept_div;
  assign accept_mul = in_valid && in_ready && !in_is_div && !cancel_tags[in_tag];
  assign accept_div = in_valid && in_ready && in_is_div && !cancel_tags[in_tag];

  wire emit_mul = m2_v && !cancel_tags[m2_tag];
  always_comb begin
    if (emit_mul) begin
      out_r     = m2_r;
      out_tag   = m2_tag;
      out_valid = 1'b1;
    end else if (div_out_valid && !cancel_tags[div_out_tag]) begin
      out_r     = div_out_r;
      out_tag   = div_out_tag;
      out_valid = 1'b1;
    end else begin
      out_r     = '0;
      out_tag   = '0;
      out_valid = 1'b0;
    end
  end

  // ---- Sequential logic ----
  // Only control/valid state is reset.  Datapath registers (m1_s1/s2, m2_r,
  // div_* operands) are gated by their valid companions (m1_v/m2_v,
  // div_active, div_out_valid) and need no reset: an inactive lane's stale
  // data never reaches out_valid (same principle as rapt_prf).  This keeps
  // ~2*XLEN*6 reset endpoints off the reset/flush network.  div_counter is
  // reset because accept_div keys off div_active alone; the counter is only
  // read while div_active, but keeping it defined avoids a sim-only X check
  // on the first post-reset division.
  always_ff @(posedge clock) begin
    // ===== MUL stage-1 load =====
    if (accept_mul) begin
      m1_s1        <= in_a;
      m1_s2        <= in_b;
      m1_op        <= in_op;
      m1_clmul_rev <= (in_op == `RAPT_ALU_CLMULH || in_op == `RAPT_ALU_CLMULR);
      m1_word      <= in_word;
      m1_tag       <= in_tag;
      m1_v         <= 1'b1;
    end else begin
      m1_v <= 1'b0;
    end

    // ===== MUL stage-1 -> stage-2 =====
    // Only m2_v publishes this payload. Keep the late cancellation lookup
    // off the wide result register's enable; invalid data is unobservable.
    m2_r <= mul_r_comb;
    if (m1_v && !cancel_tags[m1_tag]) begin
      m2_tag <= m1_tag;
      m2_v   <= 1'b1;
    end else begin
      m2_v <= 1'b0;
    end

    // ===== DIV start =====
    if (accept_div) begin
      div_op               <= in_op;
      div_s1               <= div_input_a;
      div_s2               <= div_input_b;
      div_word             <= in_word;
      div_tag              <= in_tag;

      div_quotient         <= '0;
      div_rem              <= '0;
      div_divisor          <= abs_b;
      div_dividend_shifted <= DivNumW'(abs_a);
      div_counter          <= '0;
      div_sign             <= {div_input_a[XLEN-1], div_input_b[XLEN-1]};
      div_active           <= 1'b1;
      div_norm             <= 1'b1;
      div_neg_pend         <= 1'b0;
      div_out_valid        <= 1'b0;
    end else if (div_active && cancel_tags[div_tag]) begin
      // Abort only this divider owner; older pipelined MULs remain live.
      div_active <= 1'b0;
      div_norm <= 1'b0;
      div_neg_pend <= 1'b0;
      div_out_valid <= 1'b0;
    end else if (div_active && div_norm) begin
      div_norm <= 1'b0;
      if (div_early_done) begin
        div_active    <= 1'b0;
        div_out_valid <= 1'b1;
        div_out_tag   <= div_tag;
        div_out_r     <= div_early_res;
      end else begin
        div_d3               <= {2'b0, div_divisor} + {1'b0, div_divisor, 1'b0};
        div_d5               <= {3'b0, div_divisor} + {1'b0, div_divisor, 2'b0};
        div_d7               <= {div_divisor, 3'b0} - {3'b0, div_divisor};
        div_rem              <= div_norm_rem;
        div_dividend_shifted <= div_norm_num;
        div_counter          <= div_norm_iters;
      end
    end else if (div_active) begin
      if (div_neg_pend) begin
        div_active    <= 1'b0;
        div_neg_pend  <= 1'b0;
        div_out_valid <= 1'b1;
        div_out_tag   <= div_tag;
        div_out_r     <= div_neg_res;
      end else if (div_counter == '0) begin
        if (div_need_neg) begin
          div_quotient <= div_q_next;
          div_rem      <= div_r_step;
          div_neg_pend <= 1'b1;
        end else begin
          div_active    <= 1'b0;
          div_out_valid <= 1'b1;
          div_out_tag   <= div_tag;
          div_out_r     <= div_pos_res;
        end
      end else begin
        div_quotient         <= div_q_next;
        div_rem              <= div_r_step;
        div_dividend_shifted <= {div_dividend_shifted[DivNumW-4:0], 3'b0};
        div_counter          <= div_counter - DivCntW'(1);
      end
    end else if (!emit_mul || cancel_tags[div_out_tag]) begin
      div_out_valid <= 1'b0;
    end
    if (reset || flush) begin
      m1_v          <= 1'b0;
      m2_v          <= 1'b0;
      div_active    <= 1'b0;
      div_norm      <= 1'b0;
      div_neg_pend  <= 1'b0;
      div_out_valid <= 1'b0;
      div_counter   <= '0;
    end
  end

`ifdef RAPT_SVA_ACTIVE
  `RAPT_SVA_NEXT(clock, reset || flush, MUL_CAPTURE, accept_mul, m1_v && m1_tag == $past(in_tag))
  `RAPT_SVA_NEXT(clock, reset || flush, MUL_ADVANCE, m1_v && !cancel_tags[m1_tag],
                 m2_v && m2_tag == $past(m1_tag))
  wire finish_div = div_active && !cancel_tags[div_tag]
      && ((div_norm && div_early_done)
          || (!div_norm && (div_neg_pend || (div_counter == '0 && !div_need_neg))));
  `RAPT_SVA_NEXT(clock, reset || flush, DIV_CAPTURE, finish_div,
                 div_out_valid && div_out_tag == $past(div_tag))
  `RAPT_SVA_NEXT(clock, reset || flush, DIV_HOLD,
                 div_out_valid && emit_mul && !cancel_tags[div_out_tag], div_out_valid && $stable
                 ({div_out_tag, div_out_r}))
  `RAPT_SVA_IMPLY(clock, reset || flush, MUL_WRITEBACK, emit_mul,
                  out_valid && {out_tag, out_r} == {m2_tag, m2_r})
  `RAPT_SVA_IMPLY(clock, reset || flush, DIV_WRITEBACK,
                  div_out_valid && !emit_mul && !cancel_tags[div_out_tag],
                  out_valid && {out_tag, out_r} == {div_out_tag, div_out_r})
`endif
endmodule
