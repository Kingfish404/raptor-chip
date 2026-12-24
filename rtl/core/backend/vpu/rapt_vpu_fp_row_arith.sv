`include "rapt_fp_ops.svh"
`include "rapt_sva.svh"

// One credit per row, including completely masked rows. Each 64-bit slice
// uses one mixed-precision lane and a smaller FP32-only high lane. Lane 0
// also serves the element path, widening arithmetic and ordered reductions.
module rapt_vpu_fp_row_arith (
    input logic clock,
    input logic reset,
    input logic req_valid,
    output logic req_ready,
    input logic req_double,
    input logic [3:0] lanes,
    input logic [1:0] operation,
    input logic [127:0] a,
    b,
    c,
    input logic negate_product,
    negate_addend,
    input logic [2:0] rm,
    output logic rsp_valid,
    input logic rsp_ready,
    output logic [127:0] result,
    output logic [3:0] rsp_lanes,
    output logic [4:0] flags,
    output logic illegal
);
  localparam int Latency = 4;
  wire accept = req_valid && req_ready;
  logic [Latency-1:0] valid_q, double_q;
  logic [Latency-1:0][3:0] lane_q;
  logic [3:0] enabled, ready;
  logic [3:0][63:0] value;
  logic [3:0][4:0] exceptions;
  logic [127:0] packed_result;
  logic [4:0] packed_flags;
  wire fused = operation == 2'd0;
  wire multiply = operation == 2'd3;
  wire neg_prod = fused && negate_product;
  wire neg_add = fused ? negate_addend : operation == 2'd2;

  // A masked lane never enters the arithmetic pipe. The independent token
  // tracks even an empty row through the same fixed latency.
  always_ff @(posedge clock) begin
    if (reset) valid_q <= '0;
    else valid_q <= {valid_q[Latency-2:0], accept && rm <= 3'd4};
    double_q <= {double_q[Latency-2:0], req_double};
    lane_q <= {lane_q[Latency-2:0], lanes};
  end

  for (genvar k = 0; k < 4; k++) begin : g_lane
    localparam bit Mixed = k % 2 == 0;
    localparam int MantBits = Mixed ? 53 : 24;
    wire dbl = Mixed && req_double;
    wire use_lane = req_double ? (Mixed && lanes[k/2]) : lanes[k];
    wire [63:0] x = dbl ? a[64*(k/2)+:64] : {32'hffff_ffff, a[32*k+:32]};
    wire [63:0] y = dbl ? b[64*(k/2)+:64] : {32'hffff_ffff, b[32*k+:32]};
    wire [63:0] z = dbl ? c[64*(k/2)+:64] : {32'hffff_ffff, c[32*k+:32]};
    wire [63:0] one = dbl ? 64'h3ff0_0000_0000_0000 : 64'hffff_ffff_3f80_0000;
    // Preserve the sign of a zero product for every rounding mode.
    wire [63:0] zero = dbl ? {x[63] ^ y[63], 63'd0} : {32'hffff_ffff, x[31] ^ y[31], 31'd0};
    logic [5:0] op;
    always_comb begin
      case ({
        neg_prod, neg_add
      })
        2'd0: op = dbl ? `RAPT_FP_OP_FMADD_D : `RAPT_FP_OP_FMADD_S;
        2'd1: op = dbl ? `RAPT_FP_OP_FMSUB_D : `RAPT_FP_OP_FMSUB_S;
        2'd2: op = dbl ? `RAPT_FP_OP_FNMSUB_D : `RAPT_FP_OP_FNMSUB_S;
        default: op = dbl ? `RAPT_FP_OP_FNMADD_D : `RAPT_FP_OP_FNMADD_S;
      endcase
    end
    logic [MantBits-1:0] product_a, product_b;
    wire [2*MantBits-1:0] product = product_a * product_b;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_product_valid;
    /* verilator lint_on UNUSEDSIGNAL */
    rapt_fpu_fma_pipeline #(
        .TARGET_DOUBLE(Mixed),
        .MultiFormat(Mixed),
        .Latency(Latency)
    ) u_lane (
        .clock(clock),
        .reset(reset),
        .flush(1'b0),
        .valid(accept && use_lane && rm <= 3'd4),
        .ready(ready[k]),
        .target_double(dbl),
        .op(op),
        .operand_a(x),
        .operand_b(fused || multiply ? y : one),
        .operand_c(fused ? z : multiply ? zero : y),
        .rounding_mode(rm),
        .result(value[k]),
        .flags(exceptions[k]),
        .result_valid(enabled[k]),
        .product_a(product_a),
        .product_b(product_b),
        .product_valid(unused_product_valid),
        .product(product)
    );
  end

  always_comb begin
    packed_flags = '0;
    for (int k = 0; k < 4; k++) begin
      if (enabled[k]) packed_flags |= exceptions[k];
      packed_result[k*32+:32] = value[k][31:0];
    end
    if (double_q[Latency-1]) packed_result = {value[2], value[0]};
  end

  rapt_vpu_fma_fifo #(
      .Width(132),
      .Latency(Latency)
  ) u_fifo (
      .clock(clock),
      .reset(reset),
      .req_valid(req_valid),
      .req_ready(req_ready),
      .pipe_ready(&ready),
      .bad_rm(rm > 3'd4),
      .pipe_valid(valid_q[Latency-1]),
      .pipe_result({lane_q[Latency-1], packed_result}),
      .pipe_flags(packed_flags),
      .rsp_valid(rsp_valid),
      .rsp_ready(rsp_ready),
      .result({rsp_lanes, result}),
      .flags(flags),
      .illegal(illegal)
  );

  `RAPT_SVA_NEXT(clock, reset, VPU_FP_ROW_HOLD, rsp_valid && !rsp_ready, rsp_valid && $stable
                 ({rsp_lanes, result, flags, illegal}))
endmodule
