// Single-row 128-bit in-row gather engine for vrgather.vv and vrgatherei16.vv
// when the source operand fits in one VRF register (LMUL <= 1). A registered
// output stage keeps the 16-lane byte crossbar off the VRF writeback critical
// path. For vrgatherei16.vv at SEW=8 (two 16-bit index rows), capture fills
// the lower and upper 64-bit halves on consecutive beats.
module rapt_vpu_gather_row (
    input logic clock,
    input logic reset,
    input logic capture,
    input logic gather16,
    input logic hi_half,
    input logic [1:0] sew,
    input logic [4:0] vlmax,
    input logic [127:0] src_row,
    input logic [127:0] idx_row,
    output logic [127:0] result_q
);
  logic [15:0][7:0] src_bytes;
  for (genvar b = 0; b < 16; b++) begin : g_src_bytes
    assign src_bytes[b] = src_row[b*8+:8];
  end

  // Share wide upper-bit zero checks per element lane (2x64b, 4x32b, 8x16b)
  // rather than repeating them across all 16 byte lanes.
  logic [7:0] ok_e16_lane;
  logic [7:0][2:0] sel_e16_lane;
  for (genvar l = 0; l < 8; l++) begin : g_lane16
    wire [15:0] idx16 = idx_row[l*16+:16];
    assign ok_e16_lane[l]  = (idx16[15:3] == 13'd0) && ({2'd0, idx16[2:0]} < vlmax);
    assign sel_e16_lane[l] = idx16[2:0];
  end

  logic [3:0] ok_e32_lane;
  logic [3:0][1:0] sel_e32_lane;
  for (genvar l = 0; l < 4; l++) begin : g_lane32
    wire [31:0] idx32_vv = idx_row[l*32+:32];
    wire [15:0] idx16_e32 = idx_row[l*16+:16];
    assign ok_e32_lane[l] = gather16
        ? ((idx16_e32[15:2] == 14'd0) && ({3'd0, idx16_e32[1:0]} < vlmax))
        : ((idx32_vv[31:2] == 30'd0) && ({3'd0, idx32_vv[1:0]} < vlmax));
    assign sel_e32_lane[l] = gather16 ? idx16_e32[1:0] : idx32_vv[1:0];
  end

  logic [1:0] ok_e64_lane;
  logic [1:0] sel_e64_lane;
  for (genvar l = 0; l < 2; l++) begin : g_lane64
    wire [63:0] idx64_vv = idx_row[l*64+:64];
    wire [15:0] idx16_e64 = idx_row[l*16+:16];
    assign ok_e64_lane[l] = gather16
        ? ((idx16_e64[15:1] == 15'd0) && ({4'd0, idx16_e64[0]} < vlmax))
        : ((idx64_vv[63:1] == 63'd0) && ({4'd0, idx64_vv[0]} < vlmax));
    assign sel_e64_lane[l] = gather16 ? idx16_e64[0] : idx64_vv[0];
  end

  logic [7:0] ok_e8_g16_lane;
  logic [7:0][3:0] sel_e8_g16_lane;
  for (genvar l = 0; l < 8; l++) begin : g_lane8_g16
    wire [15:0] idx16 = idx_row[l*16+:16];
    assign ok_e8_g16_lane[l]  = (idx16[15:4] == 12'd0) && ({1'b0, idx16[3:0]} < vlmax);
    assign sel_e8_g16_lane[l] = idx16[3:0];
  end

  logic [15:0] byte_valid;
  logic [15:0][3:0] byte_sel;
  logic [127:0] next_result;

  for (genvar b = 0; b < 16; b++) begin : g_gather_byte
    localparam int HalfLane = b % 8;
    localparam int Lane16   = b / 2;
    localparam int Lane32   = b / 4;
    localparam int Lane64   = b / 8;

    wire [7:0] idx8 = idx_row[b*8+:8];
    wire ok_e8 = gather16
        ? ok_e8_g16_lane[HalfLane]
        : ((idx8[7:4] == 4'd0) && ({1'b0, idx8[3:0]} < vlmax));
    wire [3:0] sel_e8 = gather16 ? sel_e8_g16_lane[HalfLane] : idx8[3:0];
    wire [3:0] sel_e16 = {sel_e16_lane[Lane16], 1'(b & 1)};
    wire [3:0] sel_e32 = {sel_e32_lane[Lane32], 2'(b & 3)};
    wire [3:0] sel_e64 = {sel_e64_lane[Lane64], 3'(b & 7)};

    always_comb begin
      case (sew)
        2'd0: begin
          byte_valid[b] = ok_e8;
          byte_sel[b] = sel_e8;
        end
        2'd1: begin
          byte_valid[b] = ok_e16_lane[Lane16];
          byte_sel[b] = sel_e16;
        end
        2'd2: begin
          byte_valid[b] = ok_e32_lane[Lane32];
          byte_sel[b] = sel_e32;
        end
        default: begin
          byte_valid[b] = ok_e64_lane[Lane64];
          byte_sel[b] = sel_e64;
        end
      endcase
    end

    assign next_result[b*8+:8] = byte_valid[b] ? src_bytes[byte_sel[b]] : 8'd0;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      result_q <= 128'd0;
    end else if (capture) begin
      if (gather16 && sew == 2'd0) begin
        if (hi_half) result_q[127:64] <= next_result[127:64];
        else result_q[63:0] <= next_result[63:0];
      end else begin
        result_q <= next_result;
      end
    end
  end
endmodule
