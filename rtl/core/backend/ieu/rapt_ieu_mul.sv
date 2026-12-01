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
  //   DIV/DIVU/REM/REMU: iterative restoring divider. One normalization cycle
  //   skips the dividend's leading zero bits (their quotient bits are zero),
  //   then two restoring steps retire per cycle: about
  //   2 + ceil(significant dividend bits / 2) cycles, serial.
  //
  // MUL results always retire at stage two. The divider holds its result
  // across a collision. If both MUL stages are full it reserves a writeback
  // cycle by leaving one launch slot empty.

  // ---------------- DIV path (serial) ----------------
  logic [XLEN-1:0] div_s1, div_s2;
  logic [               5:0] div_op;
  logic                      div_word;
  logic [         TAG_W-1:0] div_tag;

  logic [          XLEN-1:0] div_quotient;
  logic [            XLEN:0] div_remainder;
  logic [          XLEN-1:0] div_divisor;
  logic [          XLEN-1:0] div_dividend_shifted;
  logic [$clog2(XLEN+1)-1:0] div_counter;
  logic [               1:0] div_sign;
  logic                      div_active;
  logic                      div_norm;

  // Leading zeros of the aligned dividend magnitude (XLEN for zero).
  function automatic logic [$clog2(XLEN+1)-1:0] div_clz(input logic [XLEN-1:0] value);
    div_clz = $clog2(XLEN + 1)'(XLEN);
    for (int i = 0; i < XLEN; i++) if (value[i]) div_clz = $clog2(XLEN + 1)'(XLEN - 1 - i);
  endfunction
  logic [$clog2(XLEN+1)-1:0] div_lz;
  logic [$clog2(XLEN+1):0] div_start;
  logic [XLEN-1:0] div_normalized;
  assign div_lz = div_clz(div_dividend_shifted);
  assign div_start = {1'b0, div_counter} + {1'b0, div_lz};
  assign div_normalized = div_dividend_shifted << div_lz;

  // Two cascaded restoring steps. The second is skipped on an odd final bit.
  logic div_q1, div_q2, div_two;
  logic [XLEN:0] div_r1, div_r2;
  assign div_two = int'(div_counter) + 1 < XLEN;
  assign div_q1 = div_remainder >= {1'b0, div_divisor};
  assign div_r1 = ((div_q1 ? div_remainder - {1'b0, div_divisor} : div_remainder) << 1)
      + {{XLEN{1'b0}}, div_dividend_shifted[XLEN-1]};
  assign div_q2 = div_r1 >= {1'b0, div_divisor};
  assign div_r2 = ((div_q2 ? div_r1 - {1'b0, div_divisor} : div_r1) << 1)
      + {{XLEN{1'b0}}, div_dividend_shifted[XLEN-2]};

  logic [XLEN-1:0] div_q_signed, div_r_signed;
  assign div_q_signed = (div_sign == 2'b00 || div_sign == 2'b11) ? div_quotient : -div_quotient;
  assign div_r_signed = (div_sign[1] == 1'b0) ? div_remainder[XLEN:1] : -div_remainder[XLEN:1];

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
  // W operands have only 32 magnitude bits. Align them with the existing
  // serial input and skip the known-zero upper iterations; quotient bit
  // numbering and the restoring datapath remain unchanged.
  logic [XLEN-1:0] div_aligned_a;
  assign div_aligned_a = (XLEN > 32 && in_word) ? abs_a << (XLEN - 32) : abs_a;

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

  assign div_ready = !div_active && !div_out_valid;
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

      div_quotient         <= 0;
      div_remainder        <= '0;
      div_divisor          <= abs_b;
      div_dividend_shifted <= div_aligned_a;
      div_counter          <= (XLEN > 32 && in_word) ? $clog2(XLEN+1)'(XLEN - 32) : '0;
      div_sign             <= {div_input_a[XLEN-1], div_input_b[XLEN-1]};
      div_active           <= 1'b1;
      div_norm             <= 1'b1;
      div_out_valid        <= 1'b0;
    end else if (div_active && cancel_tags[div_tag]) begin
      // Abort only this divider owner; older pipelined MULs remain live.
      div_active <= 1'b0;
      div_norm <= 1'b0;
      div_out_valid <= 1'b0;
    end else if (div_active && div_norm) begin
      // Leading dividend zeros keep a zero partial remainder and produce
      // zero quotient bits (a zero divisor's result is overridden below).
      // Start at the first significant bit, exactly where the bit-serial
      // loop would first leave a zero remainder.
      div_norm <= 1'b0;
      if (div_start >= ($clog2(XLEN + 1) + 1)'(XLEN)) begin
        div_counter <= $clog2(XLEN + 1)'(XLEN);
      end else begin
        div_counter          <= div_start[$clog2(XLEN+1)-1:0];
        div_remainder        <= {{XLEN{1'b0}}, div_normalized[XLEN-1]};
        div_dividend_shifted <= div_normalized << 1;
      end
    end else if (div_active) begin
      if (div_counter == XLEN[$clog2(XLEN+1)-1:0]) begin
        // Division complete: apply sign correction and emit
        div_active    <= 1'b0;
        div_out_valid <= 1'b1;
        div_out_tag   <= div_tag;
        unique case (div_op)
          `RAPT_ALU_DIV___: begin
            if (div_s2 == 0) div_out_r <= ~'h0;
            else if (!div_word && div_s1 == ('b1 << (XLEN - 1)) && div_s2 == ~'h0)
              div_out_r <= 'b1 << (XLEN - 1);
            else if (div_word && div_s1[31:0] == 32'h8000_0000 && div_s2[31:0] == 32'hffff_ffff)
              div_out_r <= {{XLEN - 32{1'b1}}, 32'h8000_0000};
            else if (div_word) div_out_r <= {{XLEN - 32{div_q_signed[31]}}, div_q_signed[31:0]};
            else div_out_r <= div_q_signed;
          end
          `RAPT_ALU_DIVU__: begin
            if (div_s2 == 0) div_out_r <= ~'h0;
            else if (div_word) div_out_r <= {{XLEN - 32{div_quotient[31]}}, div_quotient[31:0]};
            else div_out_r <= div_quotient;
          end
          `RAPT_ALU_REM___: begin
            if (div_s2 == 0) div_out_r <= div_s1;
            else if (div_word) div_out_r <= {{XLEN - 32{div_r_signed[31]}}, div_r_signed[31:0]};
            else div_out_r <= div_r_signed;
          end
          `RAPT_ALU_REMU__: begin
            // REMUW by zero returns the low 32-bit dividend and, like
            // every W-form result, sign-extends it to XLEN.
            if (div_s2 == 0 && div_word) div_out_r <= {{XLEN - 32{div_s1[31]}}, div_s1[31:0]};
            else if (div_s2 == 0) div_out_r <= div_s1;
            else if (div_word) div_out_r <= {{XLEN - 32{div_remainder[32]}}, div_remainder[32:1]};
            else div_out_r <= div_remainder[XLEN:1];
          end
          default: div_out_r <= 0;
        endcase
      end else begin
        // Two restoring iterations (one on the final odd bit).
        div_quotient <= div_quotient
            | (XLEN'(div_q1) << (XLEN[$clog2(XLEN+1)-1:0] - 1 - div_counter))
            | (XLEN'(div_two && div_q2) << (XLEN[$clog2(XLEN+1)-1:0] - 2 - div_counter));
        div_remainder <= div_two ? div_r2 : div_r1;
        div_dividend_shifted <= div_two ? div_dividend_shifted << 2 : div_dividend_shifted << 1;
        div_counter <= div_counter + (div_two ? 2 : 1);
      end
    end else if (!emit_mul || cancel_tags[div_out_tag]) begin
      div_out_valid <= 1'b0;
    end
    if (reset || flush) begin
      m1_v          <= 1'b0;
      m2_v          <= 1'b0;
      div_active    <= 1'b0;
      div_norm      <= 1'b0;
      div_out_valid <= 1'b0;
      div_counter   <= '0;
    end
  end

`ifdef RAPT_SVA_ACTIVE
  `RAPT_SVA_NEXT(clock, reset || flush, MUL_CAPTURE, accept_mul, m1_v && m1_tag == $past(in_tag))
  `RAPT_SVA_NEXT(clock, reset || flush, MUL_ADVANCE, m1_v && !cancel_tags[m1_tag],
                 m2_v && m2_tag == $past(m1_tag))
  wire finish_div = div_active && !div_norm && int'(div_counter) == XLEN && !cancel_tags[div_tag];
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
