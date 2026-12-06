// Stream one element per clock through the existing scalar ALU / fixed-point unit.
// A widening destination row consumes half a narrow source row. A narrowing
// destination row consumes two wide source rows, one per destination bank.
module rapt_vpu_resize_row (
    input logic clock,
    input logic reset,
    input logic issue,
    input logic narrow,
    input logic narrow_vs2,
    input logic high_source_half,
    input logic high_dest_half,
    input logic [1:0] vs2_size,
    input logic [1:0] vs1_size,
    input logic [1:0] dest_size,
    input logic [63:0] vs2_lo,
    input logic [63:0] vs2_hi,
    input logic [63:0] vs1_half,
    input logic [7:0] active_lo,
    input logic [7:0] active_hi,
    output logic last,
    output logic [63:0] lane_a,
    output logic [63:0] lane_b,
    input logic [63:0] result,
    input logic saturated,
    output logic active_saturation,
    output logic [15:0][7:0] row_data
);
  logic [2:0] lane_q;
  logic [3:0] wb_byte_q;
  logic wb_valid_q, wb_active_q;

  // Only the low element is consumed. For an aligned access each narrowing
  // mux supplies the next smaller element without shifting the whole bank.
  function automatic logic [63:0] element(input logic [63:0] word, input logic [2:0] offset);
    logic [31:0] dword;
    logic [15:0] half;
    dword = offset[2] ? word[63:32] : word[31:0];
    half = offset[1] ? dword[31:16] : dword[15:0];
    return {word[63:32], dword[31:16], half[15:8], offset[0] ? half[15:8] : half[7:0]};
  endfunction

  wire [3:0] a_byte = 4'(lane_q) << vs2_size;
  wire [2:0] b_byte = lane_q << vs1_size;
  wire a_high = narrow_vs2 ? high_source_half : a_byte[3];
  assign lane_a = element(a_high ? vs2_hi : vs2_lo, a_byte[2:0]);
  assign lane_b = element(vs1_half, b_byte);
  // The wider of the two element widths determines the number of issues.
  assign last = lane_q == 3'(4'd15 >> (narrow ? vs2_size : dest_size));
  wire [3:0] dest_byte = (4'(lane_q) << dest_size) | {high_dest_half, 3'b000};
  always_ff @(posedge clock) begin
    if (reset) begin
      lane_q <= '0;
      wb_valid_q <= 1'b0;
    end else begin
      wb_valid_q <= issue;
      if (issue) lane_q <= last ? '0 : lane_q + 1'b1;
    end
    if (issue) begin
      wb_byte_q <= dest_byte;
      wb_active_q <= high_dest_half ? active_hi[lane_q] : active_lo[lane_q];
    end
  end
  assign active_saturation = wb_valid_q && wb_active_q && saturated;

  wire [3:0] within_lane = (4'd1 << dest_size) - 1'b1;
  for (genvar i = 0; i < 16; i++) begin : g_byte
    wire [2:0] source_byte = 3'(i) & within_lane[2:0];
    always_ff @(posedge clock) begin
      if (wb_valid_q && (4'(i) & ~within_lane) == wb_byte_q)
        row_data[i] <= result[source_byte*8+:8];
    end
  end
endmodule
