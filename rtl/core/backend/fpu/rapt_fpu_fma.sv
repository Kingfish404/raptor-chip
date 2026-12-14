`include "rapt_fp_ops.svh"

// Four-stage IEEE-754 fused multiply-add pipeline (one launch per cycle),
// with optional output latency padding (Latency >= 4, default 8) for callers
// that expect the legacy eight-cycle pipeline depth.
//
// Stage 1: decode, classify specials, and normalize subnormal operands.
// Stage 2: calculate the mantissa product from registered operands in parallel
//          with aligning the addend in the fixed-point work window.
// Stage 3: compound parallel-prefix add/sub, discarded-bit correction,
//          magnitude formation, balanced-tree leading-one detection, and
//          unified normal/subnormal shift precomputation.
// Stage 4: single-shift normalize/denormalize, parallel prefix increment,
//          round, and pack.
//
// The unit deliberately exposes a ready/valid boundary. The FPU execution
// pipe carries each ROB owner alongside its result and publishes completion
// only with result_valid. This creates real RTL timing boundaries; no FPGA
// multicycle exception is required for the FMA datapath.

// A technology-independent compound parallel-prefix adder computes both
// (lhs + rhs) and (lhs + rhs + 1) from one O(log2(WIDTH)) prefix tree,
// matching SystemVerilog's fixed-width addition semantics.
module rapt_fpu_prefix_adder #(
    parameter int WIDTH = 256
) (
    input  logic [WIDTH-1:0] lhs,
    input  logic [WIDTH-1:0] rhs,
    output logic [WIDTH-1:0] sum,
    output logic [WIDTH-1:0] sum_p1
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
    assign sum_p1 = lhs + rhs + {{(WIDTH - 1) {1'b0}}, 1'b1};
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
    assign sum_p1[0] = ~bit_propagate[0];
    for (genvar bit_index = 1; bit_index < WIDTH; bit_index++) begin : gen_sum_bit
      assign sum[bit_index] = bit_propagate[bit_index] ^ prefix_generate[LEVELS][bit_index-1];
      assign sum_p1[bit_index] = bit_propagate[bit_index]
          ^ (prefix_generate[LEVELS][bit_index-1] | prefix_propagate[LEVELS][bit_index-1]);
    end
  end
endmodule

// Standalone compatibility wrapper around the FMA pipeline.
module rapt_fpu_fma #(
    parameter bit TARGET_DOUBLE = 1'b0,
    parameter int Latency = 8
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
      .TARGET_DOUBLE(TARGET_DOUBLE),
      .Latency(Latency)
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
    /* verilator lint_off UNUSEDPARAM */
    parameter bit BankMagnitude = 1'b0,
    /* verilator lint_on UNUSEDPARAM */
    parameter int Latency = 8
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
  localparam int CoreStages = 4;
  localparam int PadStages = Latency > CoreStages ? Latency - CoreStages : 0;
  localparam int FracBits = (TARGET_DOUBLE || MultiFormat) ? 52 : 23;
  localparam int SinglePad = FracBits - 23;
  localparam int MantBits = FracBits + 1;
  localparam int ProductBits = 2 * MantBits;
  // Keep the exact product at bit zero. The upper p+3 bits accommodate a
  // larger addend without moving the product; bit WorkBits-1 is the sign.
  localparam int WorkBits = 3 * MantBits + 3;
  localparam int LeadingBits = $clog2(WorkBits + 1);
  localparam int TreeLevels = $clog2(WorkBits);
  localparam int TreePow2 = 1 << TreeLevels;
  localparam int LeftShiftBits = $clog2(MantBits);
  localparam int RightShiftBits = $clog2(WorkBits + 2);
  localparam int AlignLeftBits = $clog2(2 * MantBits + 2);
  localparam int AlignRightBits = $clog2(MantBits);
  localparam int IncLevels = $clog2(MantBits);

  logic format_double_c;
  logic s1_double_q, s2_double_q, s3_double_q;
  logic signed [13:0] input_bias_c, input_min_exp_c;
  logic signed [13:0] s3_min_exp_c, s3_mant_bits_c;
  logic signed [13:0] s4_min_exp_c, s4_max_exp_c, s4_bias_c;
  logic [10:0] input_inf_exp_c;

  assign format_double_c = MultiFormat ? target_double : TARGET_DOUBLE;
  assign input_bias_c = format_double_c ? 14'sd1023 : 14'sd127;
  assign input_min_exp_c = format_double_c ? -14'sd1022 : -14'sd126;
  assign input_inf_exp_c = format_double_c ? 11'h7ff : 11'h0ff;
  assign s3_min_exp_c = s2_double_q ? -14'sd1022 : -14'sd126;
  assign s3_mant_bits_c = s2_double_q ? 14'sd53 : 14'sd24;
  assign s4_min_exp_c = s3_double_q ? -14'sd1022 : -14'sd126;
  assign s4_max_exp_c = s3_double_q ? 14'sd1023 : 14'sd127;
  assign s4_bias_c = s3_double_q ? 14'sd1023 : 14'sd127;

  // Logarithmic prefix-AND incrementer computing ({1'b0, value} + 1) in
  // O(log2(MantBits)) depth, running in parallel with sticky/round_up.
  function automatic logic [MantBits:0] prefix_increment(input logic [MantBits-1:0] value);
    logic [IncLevels:0][MantBits-1:0] prop;
    logic [MantBits-1:0] carry_in;
    begin
      prop = '0;
      prop[0] = value;
      for (int lvl = 0; lvl < IncLevels; lvl++) begin
        for (int b = 0; b < MantBits; b++) begin
          if (b >= (1 << lvl)) prop[lvl+1][b] = prop[lvl][b] & prop[lvl][b-(1<<lvl)];
          else prop[lvl+1][b] = prop[lvl][b];
        end
      end
      carry_in = {prop[IncLevels][MantBits-2:0], 1'b1};
      prefix_increment = {prop[IncLevels][MantBits-1], value ^ carry_in};
    end
  endfunction

  // Balanced binary-tree leading-one detector (1-based index, 0 if zero).
  function automatic logic [LeadingBits-1:0] find_leading_one(input logic [WorkBits-1:0] value);
    logic [TreePow2-1:0] valid_lvl, next_valid;
    logic [TreePow2-1:0][TreeLevels-1:0] pos_lvl, next_pos;
    begin
      valid_lvl = TreePow2'(value);
      pos_lvl = '0;
      for (int lvl = 0; lvl < TreeLevels; lvl++) begin
        next_valid = '0;
        next_pos = '0;
        for (int i = 0; i < TreePow2 / 2; i++) begin
          if (i < (TreePow2 >> (lvl + 1))) begin
            next_valid[i] = valid_lvl[2*i+1] | valid_lvl[2*i];
            next_pos[i] = valid_lvl[2*i+1] ? pos_lvl[2*i+1] : pos_lvl[2*i];
            next_pos[i][lvl] = valid_lvl[2*i+1];
          end
        end
        valid_lvl = next_valid;
        pos_lvl = next_pos;
      end
      find_leading_one = valid_lvl[0] ? (LeadingBits'(pos_lvl[0]) + LeadingBits'(1)) : '0;
    end
  endfunction

  typedef struct packed {
    logic [MantBits-1:0] mantissa;
    logic signed [13:0]  exponent;
  } subnormal_norm_t;

  // Normalize a subnormal fraction to an internal (mantissa, exponent) pair
  // with the leading one at bit MantBits-1: value = mantissa * 2^(E - FracBits).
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

  // ---- Pipeline valid registers ----
  logic s1_valid_q, s2_valid_q, s3_valid_q, s4_valid_q;

  // ---- Stage 1 -> Stage 2 registers ----
  typedef struct packed {
    logic [MantBits-1:0] mant_c;
    logic signed [13:0] exp_a, exp_b, exp_c;
    logic product_sign, addend_sign, product_zero, addend_zero, special;
    logic [63:0] special_result;
    logic [4:0] special_flags;
    logic [2:0] rounding_mode;
  } stage1_meta_t;
  stage1_meta_t s1_meta_q;
  logic [MantBits-1:0] s1_mant_a_q, s1_mant_b_q;

  // ---- Stage 2 -> Stage 3 registers ----
  logic [ProductBits-1:0] s2_product_q;
  logic s2_product_keep_q;
  logic [WorkBits-1:0] s2_addend_term_q;
  logic s2_product_sign_q, s2_addend_sign_q;
  logic s2_product_discarded_q, s2_addend_discarded_q;
  logic signed [13:0] s2_common_base_q;
  logic s2_zero_sign_q;
  logic s2_special_q;
  logic [63:0] s2_special_result_q;
  logic [4:0] s2_special_flags_q;
  logic [2:0] s2_rounding_mode_q;

  // ---- Stage 3 -> Stage 4 registers ----
  logic [WorkBits-1:0] s3_magnitude_q;
  logic signed [13:0] s3_eff_exp_q;
  logic s3_zero_mag_q, s3_is_subnormal_q, s3_near_min_exp_q;
  logic s3_shift_left_en_q, s3_shift_overflow_q;
  logic [LeftShiftBits-1:0] s3_left_shift_q;
  logic [RightShiftBits-1:0] s3_right_shift_q;
  logic s3_sticky_mask_en_q;
  logic [RightShiftBits-1:0] s3_sticky_mask_shift_q;
  logic s3_result_sign_q;
  logic s3_zero_sign_q;
  logic s3_sticky_q;
  logic s3_special_q;
  logic [63:0] s3_special_result_q;
  logic [4:0] s3_special_flags_q;
  logic [2:0] s3_rounding_mode_q;

  // ---- Stage 4 output registers ----
  logic [63:0] result_q;
  logic [4:0] flags_q;

  // ---- Stage 1 combinational: decode, classify, normalize subnormals ----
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
  subnormal_norm_t subnormal_a_c, subnormal_b_c, subnormal_c_c;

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
      : (operand_a[63:32] == '1 ? {operand_a[22:0], {SinglePad{1'b0}}}
          : {1'b1, {FracBits - 1{1'b0}}});
    frac_b_c = format_double_c ? FracBits'(operand_b[51:0])
      : (operand_b[63:32] == '1 ? {operand_b[22:0], {SinglePad{1'b0}}}
          : {1'b1, {FracBits - 1{1'b0}}});
    frac_c_c = format_double_c ? FracBits'(operand_c[51:0])
      : (operand_c[63:32] == '1 ? {operand_c[22:0], {SinglePad{1'b0}}}
          : {1'b1, {FracBits - 1{1'b0}}});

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

  // ---- Stage 2: shared product || parallel addend alignment ----
  assign product_a = s1_mant_a_q;
  assign product_b = s1_mant_b_q;
  assign product_valid = s1_valid_q;

  logic [WorkBits-1:0] align_addend_term_c;
  logic align_product_keep_c;
  logic align_product_discarded_c, align_addend_discarded_c;
  logic signed [13:0] align_common_base_c;
  logic align_zero_sign_c;

  always_comb begin
    logic signed [13:0] product_base, addend_base, common_base;
    logic signed [14:0] base_delta;
    logic [WorkBits-1:0] addend_term;
    logic product_keep, product_discarded, addend_discarded;
    logic [AlignLeftBits-1:0] shift_left;
    logic [AlignRightBits-1:0] shift_right, mask_right;

    // Preserve the sign of the nonzero term when the other FMA term is
    // exactly zero. The opposite-sign/RDN rule applies only when two
    // nonzero magnitudes cancel exactly.
    align_zero_sign_c = (s1_meta_q.product_zero && s1_meta_q.addend_zero)
      ? ((s1_meta_q.product_sign == s1_meta_q.addend_sign)
        ? s1_meta_q.product_sign
        : (s1_meta_q.rounding_mode == 3'b010))
      : s1_meta_q.product_zero
        ? s1_meta_q.addend_sign
        : s1_meta_q.addend_zero
          ? s1_meta_q.product_sign
          : (s1_meta_q.product_sign == s1_meta_q.addend_sign)
            ? s1_meta_q.product_sign
            : (s1_meta_q.rounding_mode == 3'b010);

    product_base = s1_meta_q.exp_a + s1_meta_q.exp_b - 14'(2 * FracBits);
    addend_base = s1_meta_q.exp_c - 14'(FracBits);
    base_delta = 15'(addend_base) - 15'(product_base);
    common_base = product_base;
    addend_term = '0;
    product_keep = 1'b0;
    product_discarded = 1'b0;
    addend_discarded = 1'b0;
    shift_left = '0;
    shift_right = '0;
    mask_right = '0;

    if (!s1_meta_q.special) begin
      if (!s1_meta_q.addend_zero
          && (s1_meta_q.product_zero || int'(base_delta) > 2 * MantBits + 1)) begin
        // Here Ec - (Ea + Eb) >= p+3, so any nonzero product is strictly less
        // than a quarter addend ULP. Normalized finite inputs guarantee that
        // product != 0 iff !product_zero, so alignment is independent of product.
        common_base = addend_base - 14'(2 * MantBits);
        addend_term = WorkBits'(s1_meta_q.mant_c) << (2 * MantBits);
        product_keep = 1'b0;
        product_discarded = !s1_meta_q.product_zero;
      end else begin
        product_keep = 1'b1;
        if (base_delta >= 0) begin
          shift_left = AlignLeftBits'(base_delta);
          addend_term = WorkBits'(s1_meta_q.mant_c) << shift_left;
        end else if (-int'(base_delta) >= MantBits) begin
          addend_discarded = !s1_meta_q.addend_zero;
        end else begin
          shift_right = AlignRightBits'(-base_delta);
          mask_right = AlignRightBits'(MantBits + int'(base_delta));
          addend_term = WorkBits'(s1_meta_q.mant_c) >> shift_right;
          addend_discarded = |(s1_meta_q.mant_c & ({MantBits{1'b1}} >> mask_right));
        end
      end
    end

    align_addend_term_c = addend_term;
    align_product_keep_c = product_keep;
    align_product_discarded_c = product_discarded;
    align_addend_discarded_c = addend_discarded;
    align_common_base_c = common_base;
  end

  // ---- Stage 3: compound prefix add/sub + magnitude + LZC + shift setup ----
  logic eff_sub_c;
  logic [WorkBits-1:0] add_lhs_c, add_rhs_c, sum0_c, sum1_c, s3_magnitude_c;
  logic s3_result_sign_c;
  logic [LeadingBits-1:0] s3_leading_one_c;
  logic signed [13:0] s3_eff_exp_c;
  logic s3_zero_mag_c, s3_is_subnormal_c, s3_near_min_exp_c;
  logic s3_shift_left_en_c, s3_shift_overflow_c;
  logic [LeftShiftBits-1:0] s3_left_shift_c;
  logic [RightShiftBits-1:0] s3_right_shift_c;
  logic s3_sticky_mask_en_c;
  logic [RightShiftBits-1:0] s3_sticky_mask_shift_c;

  assign eff_sub_c = s2_product_sign_q != s2_addend_sign_q;
  assign add_lhs_c = s2_product_keep_q ? WorkBits'(s2_product_q) : '0;
  assign add_rhs_c = eff_sub_c ? ~s2_addend_term_q : s2_addend_term_q;

  rapt_fpu_prefix_adder #(
      .WIDTH(WorkBits)
  ) u_compound_adder (
      .lhs(add_lhs_c),
      .rhs(add_rhs_c),
      .sum(sum0_c),
      .sum_p1(sum1_c)
  );

  always_comb begin
    logic signed [13:0] unbiased_exp;
    logic signed [14:0] k_lsb_norm, k_lsb_sub, k_lsb;

    if (!eff_sub_c) begin
      s3_magnitude_c = sum0_c;
      s3_result_sign_c = s2_product_sign_q;
    end else if (s2_product_discarded_q) begin
      // product_keep=0, addend_term>0: ~(0 + ~C + 1) = C - 1.
      s3_magnitude_c = ~sum1_c;
      s3_result_sign_c = s2_addend_sign_q;
    end else if (s2_addend_discarded_q) begin
      // P > C whenever addend_discarded is set: P + ~C = P - C - 1.
      s3_magnitude_c = sum0_c;
      s3_result_sign_c = s2_product_sign_q;
    end else if (!sum1_c[WorkBits-1]) begin
      // Exact sticky=0 and P >= C: P + ~C + 1 = P - C.
      s3_magnitude_c = sum1_c;
      s3_result_sign_c = s2_product_sign_q;
    end else begin
      // Exact sticky=0 and P < C: ~(P + ~C) = C - P.
      s3_magnitude_c = ~sum0_c;
      s3_result_sign_c = s2_addend_sign_q;
    end

    s3_leading_one_c = find_leading_one(s3_magnitude_c);
    s3_zero_mag_c = s3_leading_one_c == '0;
    unbiased_exp = 14'(s3_leading_one_c) + s2_common_base_q - 14'sd1;
    s3_is_subnormal_c = unbiased_exp < s3_min_exp_c;
    s3_near_min_exp_c = unbiased_exp == s3_min_exp_c - 14'sd1;
    k_lsb_norm = 15'(s3_leading_one_c) - 15'(s3_mant_bits_c);
    k_lsb_sub = 15'(s3_min_exp_c) - 15'(s2_common_base_q) - 15'(s3_mant_bits_c) + 15'sd1;
    k_lsb = s3_is_subnormal_c ? k_lsb_sub : k_lsb_norm;
    s3_eff_exp_c = s3_is_subnormal_c ? s3_min_exp_c : unbiased_exp;
    s3_shift_left_en_c = k_lsb < 0;
    s3_shift_overflow_c = int'(k_lsb) > WorkBits + 1;
    s3_left_shift_c = LeftShiftBits'(-k_lsb);
    s3_right_shift_c = RightShiftBits'(k_lsb);
    s3_sticky_mask_en_c = int'(k_lsb) >= 3;
    s3_sticky_mask_shift_c = int'(k_lsb) >= WorkBits + 2
        ? '0 : RightShiftBits'(WorkBits + 2 - int'(k_lsb));
  end

  // ---- Stage 4: single-shift normalize/denormalize + parallel inc + pack ----
  logic [63:0] stage4_result_c;
  logic [4:0] stage4_flags_c;

  always_comb begin
    logic signed [13:0] eff_exp_p1, final_exp;
    logic [WorkBits+1:0] ext_mag;
    logic [WorkBits-1:0] sticky_mask;
    logic [MantBits+1:0] ext_shifted;
    logic [FracBits:0] retained, final_sig;
    logic [FracBits+1:0] retained_inc, rounded;
    logic [10:0] bias_exp0, bias_exp1, result_exponent;
    logic guard_bit, round_bit, tail_sticky, sticky_bit, inexact, round_up;
    logic precision_up, precision_full, tiny_after_rounding;
    logic carry_out, hidden_bit;

    stage4_result_c = s3_special_result_q;
    stage4_flags_c = s3_special_flags_q;
    eff_exp_p1 = s3_eff_exp_q + 14'sd1;
    bias_exp0 = 11'(s3_eff_exp_q + s4_bias_c);
    bias_exp1 = 11'(eff_exp_p1 + s4_bias_c);
    final_exp = s3_eff_exp_q;
    result_exponent = bias_exp0;
    ext_mag = {s3_magnitude_q, 2'b00};
    sticky_mask = s3_sticky_mask_en_q ? ({WorkBits{1'b1}} >> s3_sticky_mask_shift_q) : '0;
    ext_shifted = (MantBits + 2)'(ext_mag >> s3_right_shift_q);
    retained = '0;
    final_sig = '0;
    retained_inc = '0;
    rounded = '0;
    guard_bit = 1'b0;
    round_bit = 1'b0;
    tail_sticky = s3_sticky_q;
    sticky_bit = s3_sticky_q;
    inexact = 1'b0;
    round_up = 1'b0;
    precision_up = 1'b0;
    precision_full = 1'b0;
    tiny_after_rounding = 1'b0;
    carry_out = 1'b0;
    hidden_bit = 1'b0;

    if (!s3_special_q && s3_zero_mag_q) begin
      // Exact zero or total underflow to zero.
      stage4_flags_c = '0;
      round_up = s3_sticky_q
        && ((s3_rounding_mode_q == 3'b010 && s3_zero_sign_q)
          || (s3_rounding_mode_q == 3'b011 && !s3_zero_sign_q));
      stage4_result_c = s3_double_q
        ? {s3_zero_sign_q, 62'b0, round_up}
        : {32'hffff_ffff, s3_zero_sign_q, 30'b0, round_up};
      stage4_flags_c[0] = s3_sticky_q;
      stage4_flags_c[1] = s3_sticky_q;
    end else if (!s3_special_q) begin
      stage4_flags_c = '0;
      if (s3_shift_left_en_q) begin
        retained = MantBits'(s3_magnitude_q << s3_left_shift_q);
        guard_bit = 1'b0;
        round_bit = 1'b0;
        tail_sticky = s3_sticky_q;
      end else if (s3_shift_overflow_q) begin
        retained = '0;
        guard_bit = 1'b0;
        round_bit = 1'b0;
        tail_sticky = 1'b1;
      end else begin
        retained = ext_shifted[MantBits+1:2];
        guard_bit = ext_shifted[1];
        round_bit = ext_shifted[0];
        tail_sticky = s3_sticky_q | (|(s3_magnitude_q & sticky_mask));
      end

      // Prefix-AND increment runs in parallel with sticky reduction & round_up.
      retained_inc = prefix_increment(retained);

      sticky_bit = round_bit | tail_sticky;
      inexact = guard_bit | sticky_bit;
      case (s3_rounding_mode_q)
        3'b000: round_up = guard_bit && (sticky_bit || retained[0]);
        3'b001: round_up = 1'b0;
        3'b010: round_up = inexact && s3_result_sign_q;
        3'b011: round_up = inexact && !s3_result_sign_q;
        3'b100: round_up = guard_bit;
        default: round_up = 1'b0;
      endcase

      // Detect tininess after rounding at target precision with unbounded
      // exponent: only differs when unbiased_exp == min_exp - 1 and full-
      // precision rounding carries into 1.0 * 2^min_exp.
      case (s3_rounding_mode_q)
        3'b000: precision_up = round_bit && (tail_sticky || guard_bit);
        3'b001: precision_up = 1'b0;
        3'b010: precision_up = (round_bit || tail_sticky) && s3_result_sign_q;
        3'b011: precision_up = (round_bit || tail_sticky) && !s3_result_sign_q;
        3'b100: precision_up = round_bit;
        default: precision_up = 1'b0;
      endcase
      precision_full = (s3_double_q ? (&retained[FracBits-1:0]) : (&retained[22:0])) && guard_bit;
      tiny_after_rounding = s3_is_subnormal_q
          && !(s3_near_min_exp_q && precision_up && precision_full);

      rounded = round_up ? retained_inc : {1'b0, retained};
      carry_out = s3_double_q ? rounded[FracBits+1] : rounded[24];
      if (carry_out) begin
        final_sig = rounded[FracBits+1:1];
        final_exp = eff_exp_p1;
        result_exponent = bias_exp1;
      end else begin
        final_sig = rounded[FracBits:0];
        final_exp = s3_eff_exp_q;
        result_exponent = bias_exp0;
      end
      hidden_bit = s3_double_q ? final_sig[FracBits] : final_sig[23];

      if (final_exp > s4_max_exp_c) begin
        stage4_flags_c[2] = 1'b1;
        stage4_flags_c[0] = 1'b1;
        if (s3_rounding_mode_q == 3'b001
            || (s3_rounding_mode_q == 3'b010 && !s3_result_sign_q)
            || (s3_rounding_mode_q == 3'b011 && s3_result_sign_q))
          stage4_result_c = s3_double_q
            ? {s3_result_sign_q, 11'h7fe, 52'hf_ffff_ffff_ffff}
            : {32'hffff_ffff, s3_result_sign_q, 8'hfe, 23'h7f_ffff};
        else
          stage4_result_c = s3_double_q
            ? {s3_result_sign_q, 11'h7ff, 52'b0}
            : {32'hffff_ffff, s3_result_sign_q, 8'hff, 23'b0};
      end else if (final_exp < s4_min_exp_c || (final_exp == s4_min_exp_c && !hidden_bit)) begin
        stage4_result_c = s3_double_q
          ? {s3_result_sign_q, 11'b0, 52'(final_sig)}
          : {32'hffff_ffff, s3_result_sign_q, 8'b0, final_sig[22:0]};
        stage4_flags_c[1] = inexact && tiny_after_rounding;
        stage4_flags_c[0] = inexact;
      end else begin
        stage4_result_c = s3_double_q
          ? {s3_result_sign_q, result_exponent, 52'(final_sig)}
          : {32'hffff_ffff, s3_result_sign_q, result_exponent[7:0], final_sig[22:0]};
        stage4_flags_c[1] = inexact && tiny_after_rounding;
        stage4_flags_c[0] = inexact;
      end
    end
  end

  assign ready = !reset && !flush;

  always_ff @(posedge clock) begin
    // Payload is observed only with its valid/state owner. Clear control last.
    s4_valid_q <= s3_valid_q;
    s3_valid_q <= s2_valid_q;
    s2_valid_q <= s1_valid_q;
    s1_valid_q <= valid && ready;
    s1_double_q <= format_double_c;
    s2_double_q <= s1_double_q;
    s3_double_q <= s2_double_q;

    begin
      s1_mant_a_q <= mant_a_c;
      s1_mant_b_q <= mant_b_c;
      s1_meta_q <= '{
          mant_c: mant_c_c,
          exp_a: exponent_a_c,
          exp_b: exponent_b_c,
          exp_c: exponent_c_c,
          product_sign: product_sign_c,
          addend_sign: addend_sign_c,
          product_zero: a_zero_c || b_zero_c,
          addend_zero: c_zero_c,
          special: special_c,
          special_result: special_result_c,
          special_flags: special_flags_c,
          rounding_mode: rounding_mode
      };
    end
    if (s1_valid_q) begin
      s2_product_q <= product;
      s2_product_keep_q <= align_product_keep_c;
      s2_addend_term_q <= align_addend_term_c;
      s2_product_sign_q <= s1_meta_q.product_sign;
      s2_addend_sign_q <= s1_meta_q.addend_sign;
      s2_product_discarded_q <= align_product_discarded_c;
      s2_addend_discarded_q <= align_addend_discarded_c;
      s2_common_base_q <= align_common_base_c;
      s2_zero_sign_q <= align_zero_sign_c;
      s2_special_q <= s1_meta_q.special;
      s2_special_result_q <= s1_meta_q.special_result;
      s2_special_flags_q <= s1_meta_q.special_flags;
      s2_rounding_mode_q <= s1_meta_q.rounding_mode;
    end
    if (s2_valid_q) begin
      s3_magnitude_q <= s3_magnitude_c;
      s3_eff_exp_q <= s3_eff_exp_c;
      s3_zero_mag_q <= s3_zero_mag_c;
      s3_is_subnormal_q <= s3_is_subnormal_c;
      s3_near_min_exp_q <= s3_near_min_exp_c;
      s3_shift_left_en_q <= s3_shift_left_en_c;
      s3_shift_overflow_q <= s3_shift_overflow_c;
      s3_left_shift_q <= s3_left_shift_c;
      s3_right_shift_q <= s3_right_shift_c;
      s3_sticky_mask_en_q <= s3_sticky_mask_en_c;
      s3_sticky_mask_shift_q <= s3_sticky_mask_shift_c;
      s3_result_sign_q <= s3_result_sign_c;
      s3_zero_sign_q <= s2_zero_sign_q;
      s3_sticky_q <= s2_product_discarded_q || s2_addend_discarded_q;
      s3_special_q <= s2_special_q;
      s3_special_result_q <= s2_special_result_q;
      s3_special_flags_q <= s2_special_flags_q;
      s3_rounding_mode_q <= s2_rounding_mode_q;
    end
    if (s3_valid_q) begin
      result_q <= stage4_result_c;
      flags_q <= stage4_flags_c;
    end
    if (reset || flush) begin
      s1_valid_q <= 1'b0;
      s2_valid_q <= 1'b0;
      s3_valid_q <= 1'b0;
      s4_valid_q <= 1'b0;
    end
  end

  if (PadStages == 0) begin : g_direct_output
    assign result = result_q;
    assign flags = flags_q;
    assign result_valid = s4_valid_q;
  end else begin : g_padded_output
    logic [PadStages-1:0] pad_valid_q;
    logic [63:0] pad_result_q[PadStages];
    logic [4:0] pad_flags_q[PadStages];
    always_ff @(posedge clock) begin
      if (reset || flush) begin
        pad_valid_q <= '0;
      end else begin
        pad_valid_q[0] <= s4_valid_q;
        if (s4_valid_q) begin
          pad_result_q[0] <= result_q;
          pad_flags_q[0] <= flags_q;
        end
        for (int stage = 1; stage < PadStages; stage++) begin
          pad_valid_q[stage] <= pad_valid_q[stage-1];
          if (pad_valid_q[stage-1]) begin
            pad_result_q[stage] <= pad_result_q[stage-1];
            pad_flags_q[stage] <= pad_flags_q[stage-1];
          end
        end
      end
    end
    assign result = pad_result_q[PadStages-1];
    assign flags = pad_flags_q[PadStages-1];
    assign result_valid = pad_valid_q[PadStages-1];
  end
endmodule
