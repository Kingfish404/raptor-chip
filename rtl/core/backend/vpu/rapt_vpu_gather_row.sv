// One 16-byte crossbar, fed by successive vs2 rows. The two existing VALU
// operand registers hold the indices for a full destination row. Only e8
// with 16-bit indices needs the second register.
module rapt_vpu_gather_row (
    input logic clock,
    input logic reset,
    input logic capture,
    input logic gather16,
    input logic [1:0] sew,
    input logic [7:0] vlmax,
    input logic [2:0] cur_src_row,
    input logic [1:0] idx_part,
    input logic [127:0] src_row,
    input logic [127:0] idx_row,
    input logic [127:0] idx_hi,
    output logic [127:0] result_q
);
  // VLMAX <= 128. Preserve every high index bit in the overflow flag.
  wire [15:0][15:0] raw16 = {idx_hi, idx_row};
  logic [15:0][7:0] ei16;
  for (genvar i = 0; i < 16; i++) begin : g_ei16
    assign ei16[i] = {|raw16[i][15:7], raw16[i][6:0]};
  end
  // e32 and e64 consume four and two indices per destination row.
  wire [1:0][3:0][7:0] halves = ei16[7:0];
  wire [3:0][1:0][7:0] quarters = ei16[7:0];

  logic [3:0][15:0] byte_hit;
  logic [3:0][15:0][3:0] byte_sel;
  for (genvar s = 0; s < 4; s++) begin : g_sew
    localparam int Bytes = 1 << s;
    localparam int Bits  = 8 * Bytes;
    localparam int Lanes = 16 / Bytes;
    // VLMAX is a power of two. Only the low in-row bits below VLMAX
    // may vary. All other bits must match the current source row base.
    wire [7:0] lane_mask = (vlmax - 8'd1) & 8'(Lanes - 1);
    wire [7:0] row_base = 8'(cur_src_row) << (4 - s);
    for (genvar l = 0; l < Lanes; l++) begin : g_lane
      wire [Bits-1:0] raw = idx_row[l*Bits+:Bits];
      wire [7:0] vv_idx = {|raw[Bits-1:7], raw[6:0]};
      logic [7:0] ei_idx;
      if (s == 3) begin : g_quarter
        assign ei_idx = quarters[idx_part][l];
      end else if (s == 2) begin : g_half
        assign ei_idx = halves[idx_part[1]][l];
      end else begin : g_full
        assign ei_idx = ei16[l];
      end
      wire [7:0] idx = gather16 ? ei_idx : vv_idx;
      wire hit = (idx & ~lane_mask) == row_base;
      for (genvar b = 0; b < Bytes; b++) begin : g_byte
        assign byte_hit[s][l*Bytes+b] = hit;
        assign byte_sel[s][l*Bytes+b] = (idx[3:0] << s) | 4'(b);
      end
    end
  end

  wire first_src = cur_src_row == 3'd0;
  wire [15:0][7:0] src_bytes = src_row;
  for (genvar b = 0; b < 16; b++) begin : g_crossbar
    wire hit = byte_hit[sew][b];
    wire [7:0] data = src_bytes[byte_sel[sew][b]];
    // Seed unmatched bytes with zero. A later row only writes its hits.
    always_ff @(posedge clock) begin
      if (reset) result_q[b*8+:8] <= 8'd0;
      else if (capture && (first_src || hit)) result_q[b*8+:8] <= hit ? data : 8'd0;
    end
  end
endmodule
