// Align consecutive source rows to a destination row. Clamp the distance
// before scaling by SEW so even XLEN-wide offsets cannot wrap into the group.
// The scheduler streams increasing rows, including for in-place slidedown.
module rapt_vpu_slide_row #(
    parameter int XLEN = 64
) (
    input logic clock,
    input logic start,
    input logic up,
    input logic single,
    input logic [XLEN-1:0] offset,
    input logic [1:0] sew,
    input logic [7:0] vl,
    input logic [7:0] vlmax,
    input logic [2:0] row_index,
    input logic [1:0] lookahead,
    input logic [127:0] prior,
    input logic [127:0] current,
    input logic [63:0] scalar_word,
    output logic [2:0] source_row,
    output logic [127:0] data,
    output logic [15:0] enable
);
  wire [7:0] distance = single ? 8'd1 : offset >= XLEN'(vlmax) ? vlmax : offset[7:0];
  wire [7:0] delta = distance << sew;
  wire [7:0] limit = (single ? vl : vlmax) << sew;
  logic [8:0] displacement_q;
  logic [7:0] boundary_q;
  logic [2:0] last_row_q;
  always_ff @(posedge clock) begin
    if (start) begin
      displacement_q <= up ? -9'(delta) : 9'(delta);
      boundary_q <= up ? delta : limit - delta;
      last_row_q <= 3'(((vlmax << sew) - 8'd1) >> 4);
    end
  end

  // A speculative row beyond either edge supplies no live bytes. Clamp
  // to the last register, which is still ahead of an in-place write.
  wire [4:0] requested = 5'(row_index) + displacement_q[8:4] + 5'(lookahead);
  assign source_row = requested > 5'(last_row_q) ? last_row_q : requested[2:0];
  wire [127:0] aligned = 128'({current, prior} >> {displacement_q[3:0], 3'b000});
  for (genvar i = 0; i < 16; i++) begin : g_byte
    wire before_edge = {1'b0, row_index, 4'(i)} < boundary_q;
    wire from_source = before_edge ^ up;
    assign enable[i] = !up || single || from_source;
    assign data[8*i+:8] = from_source ? aligned[8*i+:8]
        : single ? scalar_word[8*(i%8)+:8] : 8'd0;
  end
endmodule
