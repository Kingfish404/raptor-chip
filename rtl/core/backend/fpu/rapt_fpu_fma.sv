`include "rapt_fp_ops.svh"

// Eight-stage IEEE-754 fused multiply-add pipeline (one launch per cycle).
//
// Stage 1: decode and normalize operands.
// Stage 2: calculate the mantissa product from registered operands.
// Stage 3: align the product/addend in the fixed-point work window.
// Stage 4: calculate the signed sum.
// Stage 5: apply the discarded-bit correction and form the magnitude.
// Stage 6: calculate the leading-one position.
// Stage 7: normalize and extract rounding information.
// Stage 8: round and pack the architectural result.
//
// The unit deliberately exposes a ready/valid boundary. The FPU execution
// pipe carries each ROB owner alongside its result and publishes completion
// only with result_valid. This creates real RTL timing boundaries; no FPGA
// multicycle exception is required for the FMA datapath.

// A technology-independent parallel-prefix adder prevents wide FMA sums from
// degrading into a linear ripple-carry chain in standard-cell synthesis.  The
// prefix network has O(log2(WIDTH)) logic depth and intentionally drops carry
// out, matching SystemVerilog's fixed-width addition semantics.
module rapt_fpu_prefix_adder #(
    parameter int WIDTH = 256
) (
    input  logic [WIDTH-1:0] lhs,
    input  logic [WIDTH-1:0] rhs,
    output logic [WIDTH-1:0] sum
);
`ifdef RAPT_FPGA_DSP
  localparam bit FpgaCarry = `RAPT_FPGA_DSP;
`elsif VERILATOR
`ifndef SYNTHESIS
  // Behavioral fixed-width addition is bit-exact with the prefix tree and
  // avoids per-cycle bit-level prefix evaluation in Verilator simulation.
  localparam bit FpgaCarry = 1'b1;
`else
  localparam bit FpgaCarry = 1'b0;
`endif
`else
  localparam bit FpgaCarry = 1'b0;
`endif
  if (FpgaCarry) begin : gen_fpga
    // Let FPGA synthesis infer the dedicated carry chain.
    assign sum = lhs + rhs;
  end else begin : gen_asic
    localparam int LEVELS = $clog2(WIDTH);
    wire [WIDTH-1:0] bit_propagate;
    wire [WIDTH-1:0] prefix_generate[LEVELS+1];
    wire [WIDTH-1:0] prefix_propagate[LEVELS+1];

    assign bit_propagate = lhs ^ rhs;
    assign prefix_generate[0] = lhs & rhs;
    assign prefix_propagate[0] = bit_propagate;

    for (genvar level = 0; level < LEVELS; level++) begin : gen_prefix_level
      localparam int DISTANCE = 1 << level;
      for (genvar bit_index = 0; bit_index < WIDTH; bit_index++) begin : gen_prefix_bit
        if (bit_index >= DISTANCE) begin : gen_combine
          assign prefix_generate[level+1][bit_index] =
            prefix_generate[level][bit_index]
            | (prefix_propagate[level][bit_index]
               & prefix_generate[level][bit_index-DISTANCE]);
          assign prefix_propagate[level+1][bit_index] =
            prefix_propagate[level][bit_index]
            & prefix_propagate[level][bit_index-DISTANCE];
        end else begin : gen_pass
          assign prefix_generate[level+1][bit_index] = prefix_generate[level][bit_index];
          assign prefix_propagate[level+1][bit_index] = prefix_propagate[level][bit_index];
        end
      end
    end

    assign sum[0] = bit_propagate[0];
    for (genvar bit_index = 1; bit_index < WIDTH; bit_index++) begin : gen_sum_bit
      assign sum[bit_index] = bit_propagate[bit_index] ^ prefix_generate[LEVELS][bit_index-1];
    end
  end
endmodule

// Standalone compatibility wrapper around the eight-stage pipeline.
module rapt_fpu_fma #(
    parameter bit TARGET_DOUBLE = 1'b0
) (
    input logic clock,
    reset,
    flush,
    valid,
    output logic ready,
    input logic [5:0] op,
    input logic [63:0] operand_a,
    operand_b,
    operand_c,
    input logic [2:0] rounding_mode,
    output logic [63:0] result,
    output logic [4:0] flags,
    output logic result_valid
);
  localparam int MantBits = TARGET_DOUBLE ? 53 : 24;
  logic [MantBits-1:0] product_a, product_b;
  logic unused_product_valid;
  logic [2*MantBits-1:0] product;
  assign product = product_a * product_b;
  rapt_fpu_fma_pipeline #(
      .TARGET_DOUBLE(TARGET_DOUBLE)
  ) u_pipeline (
      .clock(clock),
      .reset(reset),
      .flush(flush),
      .valid(valid),
      .target_double(TARGET_DOUBLE),
      .ready(ready),
      .op(op),
      .operand_a(operand_a),
      .operand_b(operand_b),
      .operand_c(operand_c),
      .rounding_mode(rounding_mode),
      .result(result),
      .flags(flags),
      .result_valid(result_valid),
      .product_a(product_a),
      .product_b(product_b),
      .product(product),
      .product_valid(unused_product_valid)
  );
endmodule

// Product is consumed after operand normalization in the second pipeline stage.
module rapt_fpu_fma_pipeline #(
    parameter bit TARGET_DOUBLE = 1'b0,
    parameter bit MultiFormat = 1'b0,
    parameter bit BankMagnitude = 1'b0
) (
    input  logic        clock,
    input  logic        reset,
    input  logic        flush,
    input  logic        valid,
    input  logic        target_double,
    output logic        ready,
    input  logic [5:0]  op,
    input  logic [63:0] operand_a,
    input  logic [63:0] operand_b,
    input  logic [63:0] operand_c,
    input  logic [2:0]  rounding_mode,
    output logic [63:0] result,
    output logic [4:0]  flags,
    output logic        result_valid,
    output logic [((TARGET_DOUBLE || MultiFormat) ? 53 : 24)-1:0] product_a,
    product_b,
    output logic product_valid,
    input logic [2*((TARGET_DOUBLE || MultiFormat) ? 53 : 24)-1:0] product
);
  localparam int FracBits = (TARGET_DOUBLE || MultiFormat) ? 52 : 23;
  localparam int SinglePad = FracBits - 23;
  localparam int MantBits = FracBits + 1;
  localparam int ProductBits = 2 * MantBits;
  // Keep the exact product at bit zero. The upper p+3 bits accommodate a
  // larger addend without moving the product; bit WorkBits-1 is the sign.
  localparam int WorkBits = 3 * MantBits + 3;
  // Finite exponents span [-1074, 1023] (D), [-149, 127] (S).
  // Product bases span [-2252, 1942] (D); 14 signed bits also cover alignment.
  // S significands are left-aligned in the D work window. The arithmetic
  // stages therefore have identical widths and contain no format selection.
  logic format_double_c;
  logic normalize_double_q, s1_double_q, align_double_q, s2_double_q;
  logic s3_double_q, s4_double_q, round_double_q;
  logic signed [13:0] input_bias_c, input_min_exp_c;
  logic signed [13:0] normalize_min_exp_c, round_min_exp_c, round_max_exp_c, round_bias_c;
  logic [10:0] input_inf_exp_c;
  integer normalize_mant_bits_c;
  assign format_double_c = MultiFormat ? target_double : TARGET_DOUBLE;
  assign input_bias_c = format_double_c ? 14'sd1023 : 14'sd127;
  assign input_min_exp_c = format_double_c ? -14'sd1022 : -14'sd126;
  assign input_inf_exp_c = format_double_c ? 11'h7ff : 11'h0ff;
  assign normalize_min_exp_c = s4_double_q ? -14'sd1022 : -14'sd126;
  assign normalize_mant_bits_c = s4_double_q ? 53 : 24;
  assign round_min_exp_c = round_double_q ? -14'sd1022 : -14'sd126;
  assign round_max_exp_c = round_double_q ? 14'sd1023 : 14'sd127;
  assign round_bias_c = round_double_q ? 14'sd1023 : 14'sd127;
  localparam int LeadingBits = $clog2(WorkBits + 1);
  localparam int LeadingGroupBits = 16;
  localparam int LeadingGroups = (WorkBits + LeadingGroupBits - 1) / LeadingGroupBits;

  // Form the discarded-bit window before reducing it. A loop with a running
  // sticky OR makes each bit depend on the previous bit in FPGA synthesis.
  function automatic logic discarded_nonzero(input logic [WorkBits-1:0] magnitude,
                                             input integer shift_amount);
    logic [WorkBits-1:0] mask;
    mask = '0;
    if (shift_amount > 1) begin
      if (shift_amount > WorkBits) mask = '1;
      else mask = {WorkBits{1'b1}} >> (WorkBits + 1 - shift_amount);
    end
    return |(magnitude & mask);
  endfunction

  function automatic logic [LeadingBits-1:0] find_leading_one(input logic [WorkBits-1:0] value);
    logic [LeadingGroups*LeadingGroupBits-1:0] padded_value;
    logic [LeadingGroups-1:0] group_nonzero;
    logic group_found;
    logic bit_found;
    begin
      padded_value = (LeadingGroups * LeadingGroupBits)'(value);
      for (int group_index = 0; group_index < LeadingGroups; group_index++)
      group_nonzero[group_index] = |padded_value[group_index*LeadingGroupBits+:LeadingGroupBits];

      find_leading_one = '0;
      group_found = 1'b0;
      for (int group_index = LeadingGroups - 1; group_index >= 0; group_index--) begin
        if (!group_found && group_nonzero[group_index]) begin
          bit_found = 1'b0;
          for (int bit_index = LeadingGroupBits - 1; bit_index >= 0; bit_index--) begin
            if (!bit_found && padded_value[group_index*LeadingGroupBits+bit_index]) begin
              find_leading_one = LeadingBits'(
                group_index * LeadingGroupBits + bit_index + 1);
              bit_found = 1'b1;
            end
          end
          group_found = 1'b1;
        end
      end
    end
  endfunction

  logic
      normalize_valid_q, s1_valid_q, align_valid_q, s2_valid_q, s3_valid_q, s4_valid_q, s5_valid_q;
  logic round_valid_q;
  logic [MantBits-1:0] round_retained_c, round_retained_q;
  logic signed [13:0] round_exponent_c, round_exponent_q;
  logic round_up_c, round_up_q, round_inexact_c, round_inexact_q;
  logic round_tiny_c, round_tiny_q, round_active_q, round_sign_q;
  logic [2:0] round_mode_q;
  logic [63:0] round_result_q, packed_result_c;
  logic [4:0] round_flags_q, packed_flags_c;

  // Stage-1 control/addend metadata must cross the product register with its
  // own operation. Keeping it only in normalization registers would combine
  // the previous product with the next launch's exponent, addend or flags.
  typedef struct packed {
    logic [MantBits-1:0] mant_c;
    logic signed [13:0] exp_a, exp_b, exp_c;
    logic product_sign, addend_sign, product_zero, addend_zero, special;
    logic [63:0] special_result;
    logic [4:0] special_flags;
    logic [2:0] rounding_mode;
  } product_metadata_t;
  product_metadata_t normalize_metadata_q;
  logic [MantBits-1:0] s1_mant_a_q, s1_mant_b_q, s1_mant_c_q;
  logic [ProductBits-1:0] s1_product_q;
  logic signed [13:0] s1_exp_a_q, s1_exp_b_q, s1_exp_c_q;
  logic s1_product_sign_q, s1_addend_sign_q;
  logic s1_product_zero_q, s1_addend_zero_q;
  logic s1_special_q;
  logic [63:0] s1_special_result_q;
  logic [4:0] s1_special_flags_q;
  logic [2:0] s1_rounding_mode_q;

  logic [WorkBits-1:0] align_product_term_q, align_addend_term_q;
  logic align_product_sign_q, align_addend_sign_q, align_discarded_sign_q;
  logic signed [13:0] align_common_base_q;
  logic align_zero_sign_q, align_sticky_q;
  logic align_special_q;
  logic [63:0] align_special_result_q;
  logic [4:0] align_special_flags_q;
  logic [2:0] align_rounding_mode_q;

  logic signed [WorkBits-1:0] s2_total_q;
  logic signed [13:0] s2_common_base_q;
  logic s2_result_sign_q, s2_discarded_sign_q;
  logic s2_sticky_q;
  logic s2_special_q;
  logic [63:0] s2_special_result_q;
  logic [4:0] s2_special_flags_q;
  logic [2:0] s2_rounding_mode_q;

  logic [WorkBits-1:0] s3_magnitude_q;
  logic signed [13:0] s3_common_base_q;
  logic s3_result_sign_q;
  logic s3_zero_sign_q;
  logic s3_sticky_q;
  logic s3_special_q;
  logic [63:0] s3_special_result_q;
  logic [4:0] s3_special_flags_q;
  logic [2:0] s3_rounding_mode_q;

  logic [WorkBits-1:0] s4_magnitude_q;
  logic [LeadingBits-1:0] s4_leading_one_q;
  logic signed [13:0] s4_common_base_q;
  logic s4_result_sign_q;
  logic s4_zero_sign_q;
  logic s4_sticky_q;
  logic s4_special_q;
  logic [63:0] s4_special_result_q;
  logic [4:0] s4_special_flags_q;
  logic [2:0] s4_rounding_mode_q;

  logic [63:0] result_q;
  logic [4:0] flags_q;

  logic sign_a_c, sign_b_c, sign_c_c;
  logic [10:0] exp_a_c, exp_b_c, exp_c_c;
  logic [FracBits-1:0] frac_a_c, frac_b_c, frac_c_c;
  logic [MantBits-1:0] mant_a_c, mant_b_c, mant_c_c;
  logic signed [13:0] exponent_a_c, exponent_b_c, exponent_c_c;
  logic product_sign_c, addend_sign_c;
  logic a_nan_c, b_nan_c, c_nan_c;
  logic a_snan_c, b_snan_c, c_snan_c;
  logic a_inf_c, b_inf_c, c_inf_c;
  logic a_zero_c, b_zero_c, c_zero_c;
  logic special_c;
  logic [63:0] special_result_c;
  logic [4:0] special_flags_c;
  logic [ProductBits-1:0] product_c;

  logic [WorkBits-1:0] align_product_term_c, align_addend_term_c;
  logic signed [13:0] align_common_base_c;
  logic align_zero_sign_c, align_sticky_c, align_discarded_sign_c;
  logic align_special_c;
  logic [63:0] align_special_result_c;
  logic [4:0] align_special_flags_c;

  logic [WorkBits-1:0] signed_product_c, signed_addend_c, sign_bias_c;
  logic [WorkBits-1:0] carry_save_sum_c, carry_save_carry_c;
  logic [WorkBits-1:0] s2_total_c;
  logic [WorkBits-1:0] magnitude_base_c, magnitude_adjust_c, s3_magnitude_c;
  logic s3_result_sign_c;
  logic [LeadingBits-1:0] s4_leading_one_c;
  logic [63:0] stage4_result_c;
  logic [4:0] stage4_flags_c;

  typedef struct packed {
    logic [MantBits-1:0] mantissa;
    logic signed [13:0]  exponent;
  } subnormal_norm_t;
  subnormal_norm_t subnormal_a_c, subnormal_b_c, subnormal_c_c;

  /* Normalize a subnormal fraction to an internal (mantissa, exponent) pair
   * with the leading one at bit MantBits-1.  Internal convention:
   *     value = mantissa * 2^(exponent - FracBits)
   * A subnormal operand has value fraction * 2^(MinExp - FracBits), so with
   * the leading one at bit FracBits the exponent is
   *     E = MinExp - FracBits + index_of_leading_one.
   * The previous code returned E = index - (FracBits-1), dropping the MinExp
   * base and corrupting every subnormal operand (e.g. double min-subnormal
   * 2^-1074 was interpreted as ~2^-51). */
  function automatic subnormal_norm_t normalize_subnormal(input logic [FracBits-1:0] fraction,
                                                          input logic signed [13:0] min_exponent);
    logic [MantBits-1:0] normalized;
    logic [$clog2(MantBits)-1:0] shift_count;
    begin
      normalized = {1'b0, fraction};
      shift_count = '0;
      for (int stage = $clog2(MantBits) - 1; stage >= 0; stage--) begin
        if ((normalized >> (MantBits - (1 << stage))) == '0) begin
          normalized = normalized << (1 << stage);
          shift_count[stage] = 1'b1;
        end
      end
      normalize_subnormal.mantissa = normalized;
      normalize_subnormal.exponent = fraction == '0
          ? min_exponent : min_exponent - $signed(14'(shift_count));
    end
  endfunction

  always_comb begin
    sign_a_c = format_double_c ? operand_a[63]
      : (operand_a[63:32] == '1 ? operand_a[31] : 1'b0);
    sign_b_c = format_double_c ? operand_b[63]
      : (operand_b[63:32] == '1 ? operand_b[31] : 1'b0);
    sign_c_c = format_double_c ? operand_c[63]
      : (operand_c[63:32] == '1 ? operand_c[31] : 1'b0);
    exp_a_c = format_double_c ? operand_a[62:52]
      : (operand_a[63:32] == '1 ? {3'b0, operand_a[30:23]} : 11'h0ff);
    exp_b_c = format_double_c ? operand_b[62:52]
      : (operand_b[63:32] == '1 ? {3'b0, operand_b[30:23]} : 11'h0ff);
    exp_c_c = format_double_c ? operand_c[62:52]
      : (operand_c[63:32] == '1 ? {3'b0, operand_c[30:23]} : 11'h0ff);
    frac_a_c = format_double_c ? FracBits'(operand_a[51:0])
      : (operand_a[63:32] == '1 ? {operand_a[22:0], {SinglePad{1'b0}}} : {1'b1, {FracBits-1{1'b0}}});
    frac_b_c = format_double_c ? FracBits'(operand_b[51:0])
      : (operand_b[63:32] == '1 ? {operand_b[22:0], {SinglePad{1'b0}}} : {1'b1, {FracBits-1{1'b0}}});
    frac_c_c = format_double_c ? FracBits'(operand_c[51:0])
      : (operand_c[63:32] == '1 ? {operand_c[22:0], {SinglePad{1'b0}}} : {1'b1, {FracBits-1{1'b0}}});

    product_sign_c = sign_a_c ^ sign_b_c
      ^ (format_double_c
        ? (op == `RAPT_FP_OP_FNMSUB_D || op == `RAPT_FP_OP_FNMADD_D)
        : (op == `RAPT_FP_OP_FNMSUB_S || op == `RAPT_FP_OP_FNMADD_S));
    addend_sign_c = sign_c_c
      ^ (format_double_c
        ? (op == `RAPT_FP_OP_FMSUB_D || op == `RAPT_FP_OP_FNMADD_D)
        : (op == `RAPT_FP_OP_FMSUB_S || op == `RAPT_FP_OP_FNMADD_S));

    a_nan_c = exp_a_c == input_inf_exp_c && frac_a_c != '0;
    b_nan_c = exp_b_c == input_inf_exp_c && frac_b_c != '0;
    c_nan_c = exp_c_c == input_inf_exp_c && frac_c_c != '0;
    a_snan_c = a_nan_c && !frac_a_c[FracBits-1];
    b_snan_c = b_nan_c && !frac_b_c[FracBits-1];
    c_snan_c = c_nan_c && !frac_c_c[FracBits-1];
    a_inf_c = exp_a_c == input_inf_exp_c && frac_a_c == '0;
    b_inf_c = exp_b_c == input_inf_exp_c && frac_b_c == '0;
    c_inf_c = exp_c_c == input_inf_exp_c && frac_c_c == '0;
    a_zero_c = exp_a_c == '0 && frac_a_c == '0;
    b_zero_c = exp_b_c == '0 && frac_b_c == '0;
    c_zero_c = exp_c_c == '0 && frac_c_c == '0;
    subnormal_a_c = normalize_subnormal(frac_a_c, input_min_exp_c);
    subnormal_b_c = normalize_subnormal(frac_b_c, input_min_exp_c);
    subnormal_c_c = normalize_subnormal(frac_c_c, input_min_exp_c);
    exponent_a_c = exp_a_c == '0
        ? subnormal_a_c.exponent : $signed({3'b0, exp_a_c}) - input_bias_c;
    exponent_b_c = exp_b_c == '0
        ? subnormal_b_c.exponent : $signed({3'b0, exp_b_c}) - input_bias_c;
    exponent_c_c = exp_c_c == '0
        ? subnormal_c_c.exponent : $signed({3'b0, exp_c_c}) - input_bias_c;

    mant_a_c = a_zero_c ? '0 : exp_a_c == '0 ? subnormal_a_c.mantissa : {1'b1, frac_a_c};
    mant_b_c = b_zero_c ? '0 : exp_b_c == '0 ? subnormal_b_c.mantissa : {1'b1, frac_b_c};
    mant_c_c = c_zero_c ? '0 : exp_c_c == '0 ? subnormal_c_c.mantissa : {1'b1, frac_c_c};
    special_result_c = format_double_c ? 64'h7ff8_0000_0000_0000
      : {32'hffff_ffff, 32'h7fc0_0000};
    special_flags_c = {a_snan_c || b_snan_c || c_snan_c, 4'b0};
    special_c = a_nan_c || b_nan_c || c_nan_c
      || (a_inf_c && b_zero_c) || (a_zero_c && b_inf_c)
      || (!a_nan_c && !b_nan_c && (a_inf_c || b_inf_c) && c_inf_c
        && addend_sign_c != product_sign_c)
      || a_inf_c || b_inf_c || c_inf_c;
    if (a_nan_c || b_nan_c || c_nan_c
        || (a_inf_c && b_zero_c) || (a_zero_c && b_inf_c)
        || (!a_nan_c && !b_nan_c && (a_inf_c || b_inf_c) && c_inf_c
          && addend_sign_c != product_sign_c)) begin
      special_result_c = format_double_c ? 64'h7ff8_0000_0000_0000
        : {32'hffff_ffff, 32'h7fc0_0000};
      special_flags_c[4] = special_flags_c[4]
        || (a_inf_c && b_zero_c) || (a_zero_c && b_inf_c)
        || (!a_nan_c && !b_nan_c && (a_inf_c || b_inf_c) && c_inf_c
          && addend_sign_c != product_sign_c);
    end else if (a_inf_c || b_inf_c) begin
      special_result_c = format_double_c ? {product_sign_c, 11'h7ff, 52'b0}
        : {32'hffff_ffff, product_sign_c, 8'hff, 23'b0};
    end else if (c_inf_c) begin
      special_result_c = format_double_c ? {addend_sign_c, 11'h7ff, 52'b0}
        : {32'hffff_ffff, addend_sign_c, 8'hff, 23'b0};
    end
  end

  assign product_a = s1_mant_a_q;
  assign product_b = s1_mant_b_q;
  assign product_valid = normalize_valid_q;
  assign product_c = product;

  always_comb begin
    logic [WorkBits-1:0] product_term;
    logic [WorkBits-1:0] addend_term;
    logic signed [13:0] product_base;
    logic signed [13:0] addend_base;
    logic signed [13:0] common_base;
    logic signed [14:0] base_delta;
    logic signed [14:0] addend_shift;
    logic product_discarded;
    logic addend_discarded;
    logic discarded_sign;

    align_product_term_c = '0;
    align_addend_term_c = '0;
    align_common_base_c = '0;
    /* Preserve the sign of the nonzero term when the other FMA term is
     * exactly zero.  The opposite-sign/RDN rule applies only when two
     * nonzero magnitudes cancel exactly. */
    align_zero_sign_c = (s1_product_zero_q && s1_addend_zero_q)
      ? ((s1_product_sign_q == s1_addend_sign_q)
        ? s1_product_sign_q
        : (s1_rounding_mode_q == 3'b010))
      : s1_product_zero_q
        ? s1_addend_sign_q
        : s1_addend_zero_q
          ? s1_product_sign_q
          : (s1_product_sign_q == s1_addend_sign_q)
            ? s1_product_sign_q
            : (s1_rounding_mode_q == 3'b010);
    align_sticky_c = 1'b0;
    align_discarded_sign_c = 1'b0;
    align_special_c = s1_special_q;
    align_special_result_c = s1_special_result_q;
    align_special_flags_c = s1_special_flags_q;
    product_term = '0;
    addend_term = '0;
    product_discarded = 1'b0;
    addend_discarded = 1'b0;
    discarded_sign = 1'b0;
    product_base = s1_exp_a_q + s1_exp_b_q - 14'(2 * FracBits);
    addend_base = s1_exp_c_q - 14'(FracBits);
    base_delta = 15'(addend_base) - 15'(product_base);
    common_base = product_base;
    addend_shift = base_delta;

    if (!s1_special_q) begin
      if (!s1_addend_zero_q && (s1_product_zero_q || int'(base_delta) > 2 * MantBits + 1)) begin
        // Here Ec - (Ea + Eb) >= p+3, so the product is strictly less than
        // a quarter addend ULP, including the binade boundary below a power
        // of two. Retain the addend exactly and the product's signed tail;
        // no product barrel shifter is needed in this case.
        common_base = addend_base - 14'(2 * MantBits);
        addend_term = WorkBits'(s1_mant_c_q) << (2 * MantBits);
        product_discarded = |s1_product_q;
      end else begin
        product_term = WorkBits'(s1_product_q);
        if (addend_shift >= 0) begin
          addend_term = WorkBits'(s1_mant_c_q) << addend_shift;
        end else if (-int'(addend_shift) >= MantBits) begin
          addend_discarded = |s1_mant_c_q;
        end else begin
          addend_term = WorkBits'(s1_mant_c_q) >> (-addend_shift);
          addend_discarded = |(s1_mant_c_q
            & ({MantBits{1'b1}} >> (MantBits + int'(addend_shift))));
        end
      end
      // The magnitude stage subtracts one window ULP when a discarded tail
      // opposes the integer sum. Sticky then represents the positive residual
      // below that corrected magnitude, preserving ties and directed rounding.
      discarded_sign = product_discarded
        ? s1_product_sign_q : s1_addend_sign_q;
      align_product_term_c = product_term;
      align_addend_term_c = addend_term;
      align_common_base_c = common_base;
      align_sticky_c = product_discarded || addend_discarded;
      align_discarded_sign_c = discarded_sign;
    end
  end

  // Convert both aligned magnitudes to two's-complement operands without a
  // carry-propagating negation.  A carry-save compressor folds in the two
  // sign-bias bits; only the following adder propagates carry.
  always_comb begin
    signed_product_c = align_product_term_q ^ {WorkBits{align_product_sign_q}};
    signed_addend_c = align_addend_term_q ^ {WorkBits{align_addend_sign_q}};
    sign_bias_c = '0;
    sign_bias_c[1:0] = {
      align_product_sign_q & align_addend_sign_q,
      align_product_sign_q ^ align_addend_sign_q
    };
    carry_save_sum_c = signed_product_c ^ signed_addend_c ^ sign_bias_c;
    carry_save_carry_c = ((signed_product_c & signed_addend_c)
        | (signed_product_c & sign_bias_c)
        | (signed_addend_c & sign_bias_c)) << 1;
  end

  rapt_fpu_prefix_adder #(
      .WIDTH(WorkBits)
  ) u_total_adder (
      .lhs(carry_save_sum_c),
      .rhs(carry_save_carry_c),
      .sum(s2_total_c)
  );

  // Fold the one-ULP discarded-bit correction into the absolute-value
  // operation. This needs one more addition, but no separate negation.
  always_comb begin
    magnitude_base_c = '0;
    magnitude_adjust_c = '0;
    s3_result_sign_c = s2_total_q[WorkBits-1];
    if (!s2_total_q[WorkBits-1]) begin
      magnitude_base_c = s2_total_q;
      if (s2_sticky_q && s2_discarded_sign_q) begin
        if (s2_total_q == '0) begin
          magnitude_adjust_c[0] = 1'b1;
          s3_result_sign_c = 1'b1;
        end else begin
          magnitude_adjust_c = '1;
        end
      end
    end else begin
      magnitude_base_c = ~s2_total_q;
      if (s2_sticky_q && !s2_discarded_sign_q) begin
        if (s2_total_q == '1) s3_result_sign_c = 1'b0;
      end else begin
        magnitude_adjust_c[0] = 1'b1;
      end
    end
  end

  rapt_fpu_prefix_adder #(
      .WIDTH(WorkBits)
  ) u_magnitude_adder (
      .lhs(magnitude_base_c),
      .rhs(magnitude_adjust_c),
      .sum(s3_magnitude_c)
  );

  always_comb begin
    logic [MantBits-1:0] magnitude_aligned;
    logic [FracBits:0] retained;
    logic result_sign;
    logic guard_bit, sticky_bit, inexact, round_up;
    logic tiny_after_rounding;
    logic precision_guard, precision_sticky, precision_up, precision_full;
    logic [FracBits:0] precision_retained;
    logic signed [13:0] exponent_value;
    integer shift_amount;
    logic [MantBits:0] denormal_input, denormal_aligned, denormal_mask;

    stage4_result_c = s4_special_result_q;
    stage4_flags_c = s4_special_flags_q;
    result_sign = s4_result_sign_q;
    retained = '0;
    guard_bit = 1'b0;
    sticky_bit = s4_sticky_q;
    inexact = 1'b0;
    round_up = 1'b0;
    tiny_after_rounding = 1'b0;
    precision_guard = 1'b0;
    precision_sticky = s4_sticky_q;
    precision_up = 1'b0;
    precision_retained = '0;
    precision_full = 1'b0;
    exponent_value = '0;
    shift_amount = 0;
    magnitude_aligned = '0;
    denormal_input = '0;
    denormal_aligned = '0;
    denormal_mask = '0;

    if (!s4_special_q && s4_leading_one_q == 0) begin
      /* Exact zero OR total underflow to zero.  If sticky captured discarded
       * bits (tiny product shifted below the WorkBits window), the true value
       * is nonzero but rounds to zero: raise NX and UF per IEEE 754. */
      round_up = s4_sticky_q
        && ((s4_rounding_mode_q == 3'b010 && s4_zero_sign_q)
          || (s4_rounding_mode_q == 3'b011 && !s4_zero_sign_q));
      stage4_result_c = s4_double_q
        ? {s4_zero_sign_q, 62'b0, round_up}
        : {32'hffff_ffff, s4_zero_sign_q, 30'b0, round_up};
      stage4_flags_c[0] = s4_sticky_q;
      stage4_flags_c[1] = s4_sticky_q;
    end else if (!s4_special_q) begin
      exponent_value = 14'(s4_leading_one_q) + s4_common_base_q - 1;
      shift_amount = integer'(s4_leading_one_q) > normalize_mant_bits_c
        ? integer'(s4_leading_one_q) - normalize_mant_bits_c : 0;
      // Round at target precision before clamping the exponent. Final
      // subnormal rounding can produce a normal encoding while still tiny.
      magnitude_aligned = MantBits'(shift_amount == 0
        ? s4_magnitude_q << (normalize_mant_bits_c - integer'(s4_leading_one_q))
        : s4_magnitude_q >> shift_amount);
      precision_retained = magnitude_aligned[MantBits-1:0];
      precision_guard = shift_amount > 0 ? s4_magnitude_q[shift_amount-1] : 1'b0;
      precision_sticky |= discarded_nonzero(s4_magnitude_q, shift_amount);
      case (s4_rounding_mode_q)
        3'b000: precision_up = precision_guard && (precision_sticky || precision_retained[0]);
        3'b001: precision_up = 1'b0;
        3'b010: precision_up = (precision_guard || precision_sticky) && result_sign;
        3'b011: precision_up = (precision_guard || precision_sticky) && !result_sign;
        3'b100: precision_up = precision_guard;
        default: precision_up = 1'b0;
      endcase
      precision_full = s4_double_q ? (&precision_retained) : (&precision_retained[23:0]);
      tiny_after_rounding = (exponent_value < normalize_min_exp_c)
        && !((exponent_value == normalize_min_exp_c - 14'sd1) && precision_up && precision_full);
      retained = precision_retained;
      guard_bit = precision_guard;
      sticky_bit = precision_sticky;
      if (exponent_value < normalize_min_exp_c) begin
        // Denormalize the unrounded normalized significand, including its guard
        // bit. Using the raw magnitude here would lose the left normalization
        // after deep cancellation. Sticky preserves every bit below the guard.
        denormal_input = {precision_retained, precision_guard};
        shift_amount = int'(normalize_min_exp_c) - int'(exponent_value);
        if (shift_amount > normalize_mant_bits_c) begin
          retained = '0;
          guard_bit = 1'b0;
          sticky_bit |= |denormal_input;
        end else begin
          denormal_aligned = denormal_input >> $clog2(MantBits + 1)'(shift_amount);
          denormal_mask = {(MantBits + 1){1'b1}} >> (MantBits + 1 - shift_amount);
          retained = denormal_aligned[MantBits:1];
          guard_bit = denormal_aligned[0];
          sticky_bit |= |(denormal_input & denormal_mask);
        end
        // Keep the clamped exponent when rounding carries into the hidden bit.
        exponent_value = normalize_min_exp_c;
      end
      inexact = guard_bit || sticky_bit;
      case (s4_rounding_mode_q)
        3'b000: round_up = guard_bit && (sticky_bit || retained[0]);
        3'b001: round_up = 1'b0;
        3'b010: round_up = inexact && result_sign;
        3'b011: round_up = inexact && !result_sign;
        3'b100: round_up = guard_bit;
        default: round_up = 1'b0;
      endcase
    end
    round_retained_c = retained;
    round_exponent_c = exponent_value;
    round_up_c = round_up;
    round_inexact_c = inexact;
    round_tiny_c = tiny_after_rounding;
  end

  always_comb begin
    logic [FracBits:0] retained;
    logic [FracBits+1:0] rounded;
    logic signed [13:0] exponent_value;
    logic [10:0] result_exponent;
    logic result_sign, inexact, tiny_after_rounding;
    packed_result_c = round_result_q;
    packed_flags_c = round_flags_q;
    retained = round_retained_q;
    exponent_value = round_exponent_q;
    result_sign = round_sign_q;
    inexact = round_inexact_q;
    tiny_after_rounding = round_tiny_q;
    rounded = '0;
    result_exponent = '0;
    if (round_active_q) begin
      rounded = {1'b0, retained} + round_up_q;
      if (round_double_q ? rounded[FracBits+1] : rounded[24]) begin
        retained = rounded[FracBits+1:1];
        exponent_value = exponent_value + 1;
      end else begin
        retained = rounded[FracBits:0];
      end
      if (exponent_value > round_max_exp_c) begin
        packed_flags_c[2] = 1'b1;
        packed_flags_c[0] = 1'b1;
        if (round_mode_q == 3'b001
          || (round_mode_q == 3'b010 && !result_sign)
          || (round_mode_q == 3'b011 && result_sign))
          packed_result_c = round_double_q
            ? {result_sign, 11'h7fe, 52'hf_ffff_ffff_ffff}
            : {32'hffff_ffff, result_sign, 8'hfe, 23'h7f_ffff};
        else
          packed_result_c = round_double_q
            ? {result_sign, 11'h7ff, 52'b0}
            : {32'hffff_ffff, result_sign, 8'hff, 23'b0};
      end else if (exponent_value < round_min_exp_c
          || (exponent_value == round_min_exp_c && !(round_double_q ? retained[FracBits] : retained[23]))) begin
        // FracBits is 23 for an FP32-only pipeline; the FP64 branch is
        // unreachable there, but both branches must elaborate in range.
        packed_result_c = round_double_q
          ? {result_sign, 11'b0, 52'(retained)}
          : {32'hffff_ffff, result_sign, 8'b0, retained[22:0]};
        packed_flags_c[1] = inexact && tiny_after_rounding;
        packed_flags_c[0] = inexact;
      end else begin
        result_exponent = 11'(exponent_value + round_bias_c);
        packed_result_c = round_double_q
          ? {result_sign, result_exponent, 52'(retained)}
          : {32'hffff_ffff, result_sign, result_exponent[7:0], retained[22:0]};
        packed_flags_c[1] = inexact && tiny_after_rounding;
        packed_flags_c[0] = inexact;
      end
    end
  end

  // The leading-one encoder and normalizer consume the same magnitude one
  // cycle apart. On FPGA both can read the history as the next value arrives.
  if (BankMagnitude) begin : g_magnitude_ram
    logic [4:0] write_ptr, encoder_ptr, normalize_ptr;
    logic [WorkBits-1:0] words[32];
    always_ff @(posedge clock) begin
      if (reset) write_ptr <= '0;
      else write_ptr <= write_ptr + 1'b1;
      encoder_ptr <= write_ptr;
      normalize_ptr <= encoder_ptr;
      if (s2_valid_q) words[write_ptr] <= s3_magnitude_c;
    end
    assign s3_magnitude_q = words[encoder_ptr];
    assign s4_magnitude_q = words[normalize_ptr];
  end else begin : g_magnitude_registers
    always_ff @(posedge clock) begin
      if (s2_valid_q) s3_magnitude_q <= s3_magnitude_c;
      if (s3_valid_q) s4_magnitude_q <= s3_magnitude_q;
    end
  end
  always_comb s4_leading_one_c = find_leading_one(s3_magnitude_q);

  assign ready = !reset && !flush;
  assign result = result_q;
  assign flags = flags_q;
  assign result_valid = s5_valid_q;

  always_ff @(posedge clock) begin
    // Payload is observed only with its valid/state owner. Clear control last.
    s5_valid_q <= round_valid_q;
    round_valid_q <= s4_valid_q;
    s4_valid_q <= s3_valid_q;
    s3_valid_q <= s2_valid_q;
    s2_valid_q <= align_valid_q;
    align_valid_q <= s1_valid_q;
    s1_valid_q <= normalize_valid_q;
    normalize_valid_q <= valid && ready;
    normalize_double_q <= format_double_c;
    s1_double_q <= normalize_double_q;
    align_double_q <= s1_double_q;
    s2_double_q <= align_double_q;
    s3_double_q <= s2_double_q;
    s4_double_q <= s3_double_q;
    round_double_q <= s4_double_q;
    begin
      s1_mant_a_q <= mant_a_c;
      s1_mant_b_q <= mant_b_c;
      normalize_metadata_q <= '{
          mant_c: mant_c_c, exp_a: exponent_a_c, exp_b: exponent_b_c, exp_c: exponent_c_c,
          product_sign: product_sign_c, addend_sign: addend_sign_c,
          product_zero: a_zero_c || b_zero_c, addend_zero: c_zero_c,
          special: special_c, special_result: special_result_c,
          special_flags: special_flags_c, rounding_mode: rounding_mode};
    end
    if (normalize_valid_q) begin
      s1_product_q <= product_c;
      s1_mant_c_q <= normalize_metadata_q.mant_c;
      s1_exp_a_q <= normalize_metadata_q.exp_a;
      s1_exp_b_q <= normalize_metadata_q.exp_b;
      s1_exp_c_q <= normalize_metadata_q.exp_c;
      s1_product_sign_q <= normalize_metadata_q.product_sign;
      s1_addend_sign_q <= normalize_metadata_q.addend_sign;
      s1_product_zero_q <= normalize_metadata_q.product_zero;
      s1_addend_zero_q <= normalize_metadata_q.addend_zero;
      s1_special_q <= normalize_metadata_q.special;
      s1_special_result_q <= normalize_metadata_q.special_result;
      s1_special_flags_q <= normalize_metadata_q.special_flags;
      s1_rounding_mode_q <= normalize_metadata_q.rounding_mode;
    end
    if (s1_valid_q) begin
      align_product_term_q <= align_product_term_c;
      align_addend_term_q <= align_addend_term_c;
      align_product_sign_q <= s1_product_sign_q;
      align_addend_sign_q <= s1_addend_sign_q;
      align_discarded_sign_q <= align_discarded_sign_c;
      align_common_base_q <= align_common_base_c;
      align_zero_sign_q <= align_zero_sign_c;
      align_sticky_q <= align_sticky_c;
      align_special_q <= align_special_c;
      align_special_result_q <= align_special_result_c;
      align_special_flags_q <= align_special_flags_c;
      align_rounding_mode_q <= s1_rounding_mode_q;
    end
    if (align_valid_q) begin
      s2_total_q <= s2_total_c;
      s2_common_base_q <= align_common_base_q;
      s2_result_sign_q <= align_zero_sign_q;
      s2_discarded_sign_q <= align_discarded_sign_q;
      s2_sticky_q <= align_sticky_q;
      s2_special_q <= align_special_q;
      s2_special_result_q <= align_special_result_q;
      s2_special_flags_q <= align_special_flags_q;
      s2_rounding_mode_q <= align_rounding_mode_q;
    end
    if (s2_valid_q) begin
      s3_common_base_q <= s2_common_base_q;
      s3_result_sign_q <= s3_result_sign_c;
      s3_zero_sign_q <= s2_result_sign_q;
      s3_sticky_q <= s2_sticky_q;
      s3_special_q <= s2_special_q;
      s3_special_result_q <= s2_special_result_q;
      s3_special_flags_q <= s2_special_flags_q;
      s3_rounding_mode_q <= s2_rounding_mode_q;
    end
    if (s3_valid_q) begin
      s4_leading_one_q <= s4_leading_one_c;
      s4_common_base_q <= s3_common_base_q;
      s4_result_sign_q <= s3_result_sign_q;
      s4_zero_sign_q <= s3_zero_sign_q;
      s4_sticky_q <= s3_sticky_q;
      s4_special_q <= s3_special_q;
      s4_special_result_q <= s3_special_result_q;
      s4_special_flags_q <= s3_special_flags_q;
      s4_rounding_mode_q <= s3_rounding_mode_q;
    end
    if (s4_valid_q) begin
      round_retained_q <= round_retained_c;
      round_exponent_q <= round_exponent_c;
      round_up_q <= round_up_c;
      round_inexact_q <= round_inexact_c;
      round_tiny_q <= round_tiny_c;
      round_active_q <= !s4_special_q && s4_leading_one_q != 0;
      round_sign_q <= s4_result_sign_q;
      round_mode_q <= s4_rounding_mode_q;
      round_result_q <= stage4_result_c;
      round_flags_q <= stage4_flags_c;
    end
    if (round_valid_q) begin
      result_q <= packed_result_c;
      flags_q <= packed_flags_c;
    end
    if (reset || flush) begin
      normalize_valid_q <= 1'b0;
      round_valid_q <= 1'b0;
      s1_valid_q <= 1'b0;
      align_valid_q <= 1'b0;
      s2_valid_q <= 1'b0;
      s3_valid_q <= 1'b0;
      s4_valid_q <= 1'b0;
      s5_valid_q <= 1'b0;
    end
  end
endmodule
