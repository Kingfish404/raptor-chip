`include "rapt.svh"

// Multi-format FMUL/FMA endpoint with one shared 53x53 product resource.
// S significands occupy the high 24 bits of the same arithmetic window as D;
// the format travels with each owner through one MUL and one FMA pipeline.
// Both operations use the product in stage 2. When SplitMulResult is clear,
// pad the four-stage FMUL result to FmaLatency (default 4, zero padding) so
// a mixed stream has one ordered result per cycle at the shared endpoint.
module rapt_fpu_fp_product #(
    parameter bit SplitMulResult = 1'b0,
    parameter int FmaLatency = 4
) (
    input logic clock,
    reset,
    flush,
    valid,
    is_fma,
    target_double,
    output logic ready,
    input logic [5:0] op,
    input logic [63:0] operand_a,
    operand_b,
    operand_c,
    input logic [2:0] rounding_mode,
    output logic [63:0] mul_result_o,
    output logic [4:0] mul_flags_o,
    output logic mul_result_valid_o,
    output logic [63:0] result,
    output logic [4:0] flags,
    output logic result_valid
);
  localparam int MantBits = 53;
  localparam int MulPad   = FmaLatency > 4 ? FmaLatency - 4 : 0;
  logic mul_ready, fma_ready, mul_valid, fma_valid;
  logic mul_product_valid, fma_product_valid;
  logic [MantBits-1:0] mul_a, mul_b, fma_a, fma_b, selected_a, selected_b;
  logic [2*MantBits-1:0] product;
  logic [63:0] mul_result, fma_result;
  logic [4:0] mul_flags, fma_flags;
  logic mul_result_valid, fma_result_valid;

  assign ready = mul_ready && fma_ready;
  assign mul_valid = valid && ready && !is_fma;
  assign fma_valid = valid && ready && is_fma;
  // Registered MUL stage-1 ownership selects the resource. With no MUL owner,
  // pre-read the FMA operands without putting valid/reset on its data path.
  assign selected_a = mul_product_valid ? mul_a : fma_a;
  assign selected_b = mul_product_valid ? mul_b : fma_b;
  assign product = selected_a * selected_b;

  rapt_fpu_mul_pipeline #(
      .TARGET_DOUBLE(1'b1),
      .MultiFormat(1'b1)
  ) u_mul (
      .clock(clock),
      .reset(reset),
      .flush(flush),
      .valid(mul_valid),
      .target_double(target_double),
      .ready(mul_ready),
      .operand_a(operand_a),
      .operand_b(operand_b),
      .rounding_mode(rounding_mode),
      .result(mul_result),
      .flags(mul_flags),
      .result_valid(mul_result_valid),
      .product_a(mul_a),
      .product_b(mul_b),
      .product_valid(mul_product_valid),
      .product(product)
  );
  rapt_fpu_fma_pipeline #(
      .BankMagnitude(`RAPT_FPGA_LUTRAM),
      .TARGET_DOUBLE(1'b1),
      .MultiFormat(1'b1),
      .Latency(FmaLatency)
  ) u_fma (
      .clock(clock),
      .reset(reset),
      .flush(flush),
      .valid(fma_valid),
      .target_double(target_double),
      .ready(fma_ready),
      .op(op),
      .operand_a(operand_a),
      .operand_b(operand_b),
      .operand_c(operand_c),
      .rounding_mode(rounding_mode),
      .result(fma_result),
      .flags(fma_flags),
      .result_valid(fma_result_valid),
      .product_a(fma_a),
      .product_b(fma_b),
      .product_valid(fma_product_valid),
      .product(product)
  );
  if (SplitMulResult) begin : g_split_mul
    assign mul_result_o = mul_result;
    assign mul_flags_o = mul_flags;
    assign mul_result_valid_o = mul_result_valid;
    assign result_valid = fma_result_valid;
    assign result = fma_result;
    assign flags = fma_flags;
  end else if (MulPad == 0) begin : g_direct_mul
    assign mul_result_o = mul_result;
    assign mul_flags_o = mul_flags;
    assign mul_result_valid_o = mul_result_valid;
    assign result_valid = mul_result_valid || fma_result_valid;
    assign result = mul_result_valid ? mul_result : fma_result;
    assign flags = mul_result_valid ? mul_flags : fma_flags;
    `RAPT_SVA(clock, reset || flush, FP_PRODUCT_ONE_RESULT, !(mul_result_valid && fma_result_valid))
  end else begin : g_pad_mul
    logic [MulPad-1:0] mul_delay_valid;
    logic [68:0] delayed_mul;
    always_ff @(posedge clock) begin
      if (reset || flush) mul_delay_valid <= '0;
      else begin
        mul_delay_valid[0] <= mul_result_valid;
        for (int stage = 1; stage < MulPad; stage++)
        mul_delay_valid[stage] <= mul_delay_valid[stage-1];
      end
    end
    if (`RAPT_FPGA_LUTRAM && MulPad == 4) begin : g_mul_delay_ram
      logic [1:0] phase;
      // Read each word when the write cursor wraps, at the fourth pipeline stage.
      logic [68:0] words[4];
      always_ff @(posedge clock) begin
        if (reset) phase <= '0;
        else phase <= phase + 1'b1;
        if (mul_result_valid) words[phase] <= {mul_result, mul_flags};
      end
      assign delayed_mul = words[phase];
    end else begin : g_mul_delay_registers
      logic [68:0] stages[MulPad];
      always_ff @(posedge clock) begin
        if (mul_result_valid) stages[0] <= {mul_result, mul_flags};
        for (int stage = 1; stage < MulPad; stage++)
        if (mul_delay_valid[stage-1]) stages[stage] <= stages[stage-1];
      end
      assign delayed_mul = stages[MulPad-1];
    end
    assign mul_result_o = mul_result;
    assign mul_flags_o = mul_flags;
    assign mul_result_valid_o = mul_result_valid;
    assign result_valid = mul_delay_valid[MulPad-1] || fma_result_valid;
    assign result = mul_delay_valid[MulPad-1] ? delayed_mul[68:5] : fma_result;
    assign flags = mul_delay_valid[MulPad-1] ? delayed_mul[4:0] : fma_flags;
    `RAPT_SVA(clock, reset || flush, FP_PRODUCT_ONE_RESULT,
              !(mul_delay_valid[MulPad-1] && fma_result_valid))
  end

  `RAPT_SVA(clock, reset || flush, FP_PRODUCT_ONE_OWNER, !(mul_product_valid && fma_product_valid))
endmodule
