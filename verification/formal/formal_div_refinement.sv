`include "rapt.svh"

// A canonical, MSB-first unsigned divider: consume input bits, compare the
// appended remainder, and shift the quotient. The production divider instead
// early-outs trivial cases, skips leading zero quotient bits using quotient
// span normalization, runs parallel radix-8 (3 bits/cycle) restoring steps,
// and performs a registered negate cycle only when signed negation is needed.
// Their state correspondence is asserted, including normalization and W forms.
module formal_div_refinement #(
    parameter int XLEN = 32,
    parameter int TagBits = 2,
    parameter bit UseDsp = 0,
    parameter bit AllowMultiply = 0
) (
    input logic clock,
    reset,
    flush,
    valid,
    word,
    input logic [1+AllowMultiply:0] operation,
    input logic [XLEN-1:0] a,
    b,
    input logic [TagBits-1:0] tag,
    input logic [(1<<TagBits)-1:0] cancel,
    output logic correct,
    output logic [(AllowMultiply ? 18 : 10)-1:0] witnessed
);
  logic [9:0] div_witnessed;
  assign witnessed[9:0] = div_witnessed;

  localparam int DivLog2W = $clog2(XLEN);
  localparam int DivPadW = ((XLEN + 1) / 3) * 3;
  localparam int DivNumW = (DivPadW > XLEN) ? DivPadW : XLEN;
  localparam int DivMaxIters = DivPadW / 3;
  localparam int DivCntW = $clog2(DivMaxIters);
  localparam int CountBits = $clog2(DivNumW + 1);
  typedef logic [CountBits-1:0] count_t;

  logic [5:0] opcode;
  wire is_multiply;
  if (AllowMultiply) assign is_multiply = operation[2];
  else assign is_multiply = 1'b0;
  always_comb begin
    case (operation[1:0])
      0: opcode = `RAPT_ALU_DIV___;
      1: opcode = `RAPT_ALU_DIVU__;
      2: opcode = `RAPT_ALU_REM___;
      3: opcode = `RAPT_ALU_REMU__;
    endcase
    if (is_multiply) begin
      case (operation[1:0])
        0: opcode = `RAPT_ALU_MUL___;
        1: opcode = `RAPT_ALU_MULH__;
        2: opcode = `RAPT_ALU_MULHSU;
        3: opcode = `RAPT_ALU_MULHU_;
      endcase
      if (valid && word) assume (operation[1:0] == 0);
    end
    if (valid && XLEN == 32) assume (!word);
  end

  logic ready, div_ready_dut, out_valid;
  logic [XLEN-1:0] out_r;
  logic [TagBits-1:0] out_tag;
  rapt_ieu_mul #(
      .XLEN(XLEN),
      .TAG_W(TagBits),
      .UseDsp(UseDsp)
  ) dut (
      .clock,
      .reset,
      .flush,
      .cancel_tags(cancel),
      .in_a(a),
      .in_b(b),
      .in_op(opcode),
      .in_word(word),
      .in_tag(tag),
      .in_valid(valid),
      .in_ready(ready),
      .div_ready(div_ready_dut),
      .out_r,
      .out_tag,
      .out_valid
  );

  function automatic logic [XLEN-1:0] narrow_operand(input logic [XLEN-1:0] value,
                                                     input logic is_word, is_signed);
    if (is_word && XLEN == 64) begin
      if (is_signed) return XLEN'($signed(value[31:0]));
      return XLEN'(value[31:0]);
    end
    return value;
  endfunction

  function automatic logic [DivLog2W-1:0] msb_index(input logic [XLEN-1:0] value);
    msb_index = '0;
    for (int bit_index = 0; bit_index < XLEN; bit_index++) begin
      if (value[bit_index]) msb_index = DivLog2W'(bit_index);
    end
  endfunction

  function automatic logic [DivCntW-1:0] calc_norm_iters(input logic [XLEN-1:0] num,
                                                         input logic [XLEN-1:0] den);
    logic [DivLog2W-1:0] span;
    span = msb_index(num) - msb_index(den);
    calc_norm_iters = '0;
    for (int g = 0; g < DivMaxIters; g++) begin
      if (int'(span) >= 3 * g) calc_norm_iters = DivCntW'(g);
    end
  endfunction

  function automatic count_t mul3_plus3(input logic [DivCntW-1:0] n);
    count_t ext;
    ext = count_t'(n);
    return (ext << 1) + ext + count_t'(3);
  endfunction

  wire signed_operation = !operation[0];
  wire [XLEN-1:0] operand_a = narrow_operand(a, word, signed_operation);
  wire [XLEN-1:0] operand_b = narrow_operand(b, word, signed_operation);
  wire negative_a = signed_operation && operand_a[XLEN-1];
  wire negative_b = signed_operation && operand_b[XLEN-1];
  wire [XLEN-1:0] magnitude_a = negative_a ? -operand_a : operand_a;
  wire [XLEN-1:0] magnitude_b = negative_b ? -operand_b : operand_b;

  logic seen_reset = 0;
  logic busy, normalizing, neg_pend, emission;
  logic [TagBits-1:0] owner, result_tag;
  logic [XLEN-1:0] dividend, divisor, quotient, remainder, prefix;
  logic [DivNumW-1:0] rem_bits;
  logic [XLEN-1:0] original_a, original_b, result_value;
  logic held_word, sign_a, sign_b;
  logic [1:0] held_operation;
  logic [5:0] held_opcode;
  logic [5:0] expected_opcode;
  always_comb begin
    case (held_operation)
      0: expected_opcode = `RAPT_ALU_DIV___;
      1: expected_opcode = `RAPT_ALU_DIVU__;
      2: expected_opcode = `RAPT_ALU_REM___;
      3: expected_opcode = `RAPT_ALU_REMU__;
    endcase
  end

  logic [DivCntW-1:0] iters_left, total_iters;
  count_t age;
  wire [DivCntW-1:0] norm_iters = calc_norm_iters(dividend, divisor);
  wire [CountBits-1:0] norm_bits = mul3_plus3(norm_iters);
  wire [CountBits-1:0] remaining = (!normalizing && !neg_pend) ? mul3_plus3(iters_left) : '0;
  wire early_zero = (divisor == '0);
  wire early_one = (divisor == XLEN'(1));
  wire early_lt = (dividend < divisor);
  wire early_done = early_zero || early_one || early_lt;
  wire need_neg = (held_operation == 2'd0 && (sign_a != sign_b))
      || (held_operation == 2'd2 && sign_a);

  // Arithmetic at this single combinational interface is proved separately
  // for every operand/opcode/W selector. In mixed mode the runner replaces
  // it with one free value, used by both the DUT and this transport monitor.
  logic mul_v1, mul_v2;
  logic [TagBits-1:0] mul_tag1, mul_tag2;
  logic [XLEN-1:0] mul_a1, mul_b1, mul_result2;
  logic [5:0] mul_opcode1;
  logic mul_word1;
  wire visible_multiply = mul_v2 && !cancel[mul_tag2];
  wire visible_divide = emission && !cancel[result_tag] && !visible_multiply;
  wire can_divide = !busy && (!emission || !mul_v2);
  wire can_multiply = !(emission && mul_v1 && mul_v2);
  wire accepted = valid && can_divide && !cancel[tag] && !is_multiply;
  wire accepted_multiply = valid && can_multiply && !cancel[tag] && is_multiply;
  always_ff @(posedge clock) begin
    mul_result2 <= AllowMultiply ? dut.mul_r_comb : '0;
    mul_v1 <= accepted_multiply;
    mul_v2 <= mul_v1 && !cancel[mul_tag1];
    if (accepted_multiply) begin
      mul_a1 <= a;
      mul_b1 <= b;
      mul_opcode1 <= opcode;
      mul_word1 <= word;
      mul_tag1 <= tag;
    end
    if (mul_v1 && !cancel[mul_tag1]) mul_tag2 <= mul_tag1;
    if (reset || flush) begin
      mul_v1 <= 0;
      mul_v2 <= 0;
    end
  end

  // Canonical MSB-first radix-8 restoring step matching div.smt2.
  wire [XLEN+1:0] expected_d3 = {2'b0, divisor} + {1'b0, divisor, 1'b0};
  wire [XLEN+2:0] expected_d5 = {3'b0, divisor} + {1'b0, divisor, 2'b0};
  wire [XLEN+2:0] expected_d7 = {divisor, 3'b0} - {3'b0, divisor};
  logic [XLEN+2:0] appended_r8;
  logic [XLEN+3:0] r8_sub1, r8_sub2, r8_sub3, r8_sub4, r8_sub5, r8_sub6, r8_sub7;
  logic [2:0] q_digit;
  logic [XLEN+3:0] residue_r8;
  logic [XLEN+2:0] wide_q_r8, wide_prefix_r8;
  logic [XLEN-1:0] remainder3, quotient3, prefix3;
  always_comb begin
    appended_r8 = {remainder, rem_bits[DivNumW-1-:3]};
    r8_sub1 = {1'b0, appended_r8} - {4'b0, divisor};
    r8_sub2 = {1'b0, appended_r8} - {3'b0, divisor, 1'b0};
    r8_sub3 = {1'b0, appended_r8} - {2'b0, expected_d3};
    r8_sub4 = {1'b0, appended_r8} - {2'b0, divisor, 2'b0};
    r8_sub5 = {1'b0, appended_r8} - {1'b0, expected_d5};
    r8_sub6 = {1'b0, appended_r8} - {1'b0, expected_d3, 1'b0};
    r8_sub7 = {1'b0, appended_r8} - {1'b0, expected_d7};
    if (!r8_sub7[XLEN+3]) begin
      q_digit = 3'd7;
      residue_r8 = r8_sub7;
    end else if (!r8_sub6[XLEN+3]) begin
      q_digit = 3'd6;
      residue_r8 = r8_sub6;
    end else if (!r8_sub5[XLEN+3]) begin
      q_digit = 3'd5;
      residue_r8 = r8_sub5;
    end else if (!r8_sub4[XLEN+3]) begin
      q_digit = 3'd4;
      residue_r8 = r8_sub4;
    end else if (!r8_sub3[XLEN+3]) begin
      q_digit = 3'd3;
      residue_r8 = r8_sub3;
    end else if (!r8_sub2[XLEN+3]) begin
      q_digit = 3'd2;
      residue_r8 = r8_sub2;
    end else if (!r8_sub1[XLEN+3]) begin
      q_digit = 3'd1;
      residue_r8 = r8_sub1;
    end else begin
      q_digit = 3'd0;
      residue_r8 = {1'b0, appended_r8};
    end
    remainder3 = residue_r8[XLEN-1:0];
    wide_q_r8 = {quotient, q_digit};
    quotient3 = wide_q_r8[XLEN-1:0];
    wide_prefix_r8 = {prefix, rem_bits[DivNumW-1-:3]};
    prefix3 = wide_prefix_r8[XLEN-1:0];
  end

  function automatic logic [XLEN-1:0] format_result(
      input logic [XLEN-1:0] q_val, input logic [XLEN-1:0] r_val, input logic [XLEN-1:0] orig_a,
      input logic [XLEN-1:0] den_val, input logic [1:0] op_val, input logic s_a, input logic s_b,
      input logic w_val);
    logic [XLEN-1:0] corr_q, corr_r, res;
    corr_q = (s_a != s_b) ? -q_val : q_val;
    corr_r = s_a ? -r_val : r_val;
    if (op_val[1]) begin
      res = (den_val == '0) ? orig_a : corr_r;
    end else begin
      res = (den_val == '0) ? '1 : corr_q;
    end
    if (w_val && XLEN == 64) res = XLEN'($signed(res[31:0]));
    return res;
  endfunction

  wire [XLEN-1:0] early_q = early_one ? dividend : '0;
  wire [XLEN-1:0] early_r = early_one ? '0 : dividend;
  wire [XLEN-1:0] expected_early = format_result(
      early_q, early_r, original_a, divisor, held_operation, sign_a, sign_b, held_word);
  wire [XLEN-1:0] expected_step = format_result(
      quotient3, remainder3, original_a, divisor, held_operation, sign_a, sign_b, held_word);
  wire [XLEN-1:0] expected_neg = format_result(
      quotient, remainder, original_a, divisor, held_operation, sign_a, sign_b, held_word);

  always_ff @(posedge clock) begin
    if (reset) begin
      seen_reset <= 1;
      div_witnessed[9:0] <= '0;
    end else if (seen_reset) begin
      if (visible_divide) begin
        div_witnessed[held_operation] <= 1;
        if (held_word) div_witnessed[4] <= 1;
        if (original_b == 0) div_witnessed[5] <= 1;
        if (sign_a && sign_b) div_witnessed[6] <= 1;
        if (dividend[XLEN-1] && divisor == 1) div_witnessed[9] <= 1;
      end
      if (busy && cancel[owner]) div_witnessed[7] <= 1;
      if (busy && flush) div_witnessed[8] <= 1;
    end
    emission <= emission && !cancel[result_tag] && visible_multiply;
    if (busy) age <= age + 1;
    if (accepted) begin
      busy <= 1;
      normalizing <= 1;
      neg_pend <= 0;
      owner <= tag;
      dividend <= magnitude_a;
      divisor <= magnitude_b;
      quotient <= 0;
      remainder <= 0;
      prefix <= 0;
      rem_bits <= DivNumW'(magnitude_a);
      original_a <= operand_a;
      original_b <= operand_b;
      sign_a <= negative_a;
      sign_b <= negative_b;
      held_operation <= operation[1:0];
      held_opcode <= opcode;
      held_word <= word;
      iters_left <= '0;
      total_iters <= '0;
      age <= 0;
    end else if (busy && cancel[owner]) begin
      busy <= 0;
      normalizing <= 0;
      neg_pend <= 0;
    end else if (busy && normalizing) begin
      normalizing <= 0;
      if (early_done) begin
        busy <= 0;
        emission <= 1;
        result_value <= expected_early;
        result_tag <= owner;
      end else begin
        remainder <= (int'(norm_bits) >= XLEN) ? '0 : (dividend >> norm_bits);
        prefix <= (int'(norm_bits) >= XLEN) ? '0 : (dividend >> norm_bits);
        rem_bits <= DivNumW'(dividend) << (count_t'(DivNumW) - norm_bits);
        iters_left <= norm_iters;
        total_iters <= norm_iters;
      end
    end else if (busy && neg_pend) begin
      busy <= 0;
      neg_pend <= 0;
      emission <= 1;
      result_value <= expected_neg;
      result_tag <= owner;
    end else if (busy) begin
      if (iters_left == '0) begin
        if (need_neg) begin
          quotient <= quotient3;
          remainder <= remainder3;
          prefix <= prefix3;
          rem_bits <= '0;
          neg_pend <= 1;
        end else begin
          busy <= 0;
          emission <= 1;
          result_value <= expected_step;
          result_tag <= owner;
        end
      end else begin
        quotient <= quotient3;
        remainder <= remainder3;
        prefix <= prefix3;
        rem_bits <= {rem_bits[DivNumW-4:0], 3'b0};
        iters_left <= iters_left - DivCntW'(1);
      end
    end
    if (reset || flush) begin
      busy <= 0;
      normalizing <= 0;
      neg_pend <= 0;
      emission <= 0;
      iters_left <= '0;
      total_iters <= '0;
      age <= 0;
    end
  end

  if (AllowMultiply) begin : g_mixed_covers
    logic [7:0] mixed_witnessed;
    assign witnessed[17:10] = mixed_witnessed;
    logic saw_divide_result;
    logic saw_cancelled_divide;
    logic [TagBits-1:0] cancelled_tag;
    logic reuse1, reuse2;
    logic [2:0] sequence_phase;
    always_ff @(posedge clock) begin
      reuse1 <= accepted_multiply && saw_cancelled_divide && tag == cancelled_tag;
      reuse2 <= reuse1 && mul_v1 && !cancel[mul_tag1];
      if (busy && cancel[owner]) begin
        saw_cancelled_divide <= 1;
        cancelled_tag <= owner;
      end
      if (visible_divide) saw_divide_result <= 1;
      if (seen_reset) begin
        if (visible_multiply && busy) mixed_witnessed[0] <= 1;
        if (visible_divide && accepted_multiply) mixed_witnessed[1] <= 1;
        if (emission && visible_multiply && !cancel[result_tag]) mixed_witnessed[2] <= 1;
        if (sequence_phase == 3 && visible_divide) mixed_witnessed[3] <= 1;
        if (saw_divide_result && visible_multiply) mixed_witnessed[4] <= 1;
        if (visible_multiply && reuse2) mixed_witnessed[5] <= 1;
        if (visible_multiply && busy && cancel[owner] && mul_tag2 != owner) mixed_witnessed[6] <= 1;
        if (flush && busy && (mul_v1 || mul_v2)) mixed_witnessed[7] <= 1;
      end
      case (sequence_phase)
        0: if (accepted_multiply) sequence_phase <= 1;
        1: if (accepted) sequence_phase <= 2;
        2: if (visible_multiply) sequence_phase <= 3;
        3: if (visible_divide) sequence_phase <= 0;
        default: sequence_phase <= 0;
      endcase
      if (reset || flush) begin
        saw_divide_result <= 0;
        saw_cancelled_divide <= 0;
        sequence_phase <= 0;
        reuse1 <= 0;
        reuse2 <= 0;
      end
      if (reset) mixed_witnessed <= '0;
    end
  end

  wire [XLEN:0] two_q_plus_r = {quotient, 1'b0} + {1'b0, remainder};

  always_comb begin
    correct = 1;
    if (seen_reset) begin
      correct &= !(busy && emission);
      correct &= dut.div_active == busy;
      correct &= div_ready_dut == can_divide;
      correct &= ready == (is_multiply ? can_multiply : can_divide);
      correct &= dut.m1_v == mul_v1 && dut.m2_v == mul_v2;
      if (!AllowMultiply) correct &= !mul_v1 && !mul_v2;
      if (mul_v1) begin
        correct &= {dut.m1_s1, dut.m1_s2, dut.m1_op, dut.m1_word, dut.m1_tag}
            == {mul_a1, mul_b1, mul_opcode1, mul_word1, mul_tag1};
      end
      if (mul_v2) correct &= dut.m2_tag == mul_tag2;
      correct &= dut.div_out_valid == emission;
      if (emission) correct &= dut.div_out_r == result_value && dut.div_out_tag == result_tag;
      correct &= out_valid == (visible_divide || visible_multiply);
      if (visible_divide) correct &= out_r == result_value && out_tag == result_tag;
      if (visible_multiply) correct &= out_r == mul_result2 && out_tag == mul_tag2;
      if (busy) begin
        correct &= !(normalizing && neg_pend);
        correct &= dut.div_norm == normalizing;
        correct &= dut.div_neg_pend == neg_pend;
        correct &= dut.div_tag == owner && dut.div_word == held_word;
        correct &= dut.div_s1 == original_a && dut.div_s2 == original_b;
        correct &= dut.div_op == held_opcode;
        correct &= dut.div_sign == {original_a[XLEN-1], original_b[XLEN-1]};
        correct &= dut.div_divisor == divisor;
        correct &= held_opcode == expected_opcode;
        correct &= sign_a == (!held_operation[0] && original_a[XLEN-1]);
        correct &= sign_b == (!held_operation[0] && original_b[XLEN-1]);
        correct &= dividend == (sign_a ? -original_a : original_a);
        correct &= divisor == (sign_b ? -original_b : original_b);
        if (held_word && XLEN == 64) begin
          correct &= original_a == narrow_operand(original_a, 1'b1, !held_operation[0]);
          correct &= original_b == narrow_operand(original_b, 1'b1, !held_operation[0]);
        end
        if (normalizing) begin
          correct &= age == '0;
          correct &= iters_left == '0 && total_iters == '0;
          correct &= dut.div_counter == '0;
          correct &= dut.div_quotient == '0 && dut.div_rem == '0;
          correct &= rem_bits == DivNumW'(dividend);
          correct &= dut.div_dividend_shifted == rem_bits;
          correct &= quotient == '0 && remainder == '0 && prefix == '0;
        end else if (neg_pend) begin
          correct &= need_neg;
          correct &= divisor >= XLEN'(2) && dividend >= divisor;
          correct &= iters_left == '0;
          correct &= total_iters <= DivCntW'(DivMaxIters - 1);
          correct &= int'(age) == int'(total_iters) + 2;
          correct &= age <= count_t'(DivMaxIters + 1);
          correct &= prefix == dividend;
          correct &= remainder < divisor;
          correct &= !quotient[XLEN-1];
          correct &= two_q_plus_r <= {1'b0, prefix};
          correct &= dut.div_quotient == quotient;
          correct &= dut.div_rem == remainder;
        end else begin
          correct &= divisor >= XLEN'(2) && dividend >= divisor;
          correct &= total_iters <= DivCntW'(DivMaxIters - 1);
          correct &= iters_left <= total_iters;
          correct &= int'(age) + int'(iters_left) == int'(total_iters) + 1;
          correct &= age <= count_t'(DivMaxIters);
          correct &= prefix == ((int'(remaining) >= XLEN) ? '0 : (dividend >> remaining));
          correct &= rem_bits == (DivNumW'(dividend) << (count_t'(DivNumW) - remaining));
          correct &= remainder < divisor;
          correct &= !quotient[XLEN-1];
          correct &= two_q_plus_r <= {1'b0, prefix};
          correct &= (residue_r8[XLEN+3:XLEN] == '0) && (wide_q_r8[XLEN+2:XLEN] == '0)
              && (wide_prefix_r8[XLEN+2:XLEN] == '0);
          correct &= dut.div_counter == iters_left;
          correct &= dut.div_rem == remainder;
          correct &= dut.div_quotient == quotient;
          correct &= dut.div_dividend_shifted == rem_bits;
          correct &= dut.div_d3 == expected_d3;
          correct &= dut.div_d5 == expected_d5;
          correct &= dut.div_d7 == expected_d7;
        end
      end
    end
  end
endmodule
