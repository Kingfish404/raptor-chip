// One predicate word (64 bits when WideWord=1, 8 bits otherwise), tagged by
// element index. The owner clears the cache on each new instruction and must
// not fill it if its source can be modified before all bits are consumed.
module rapt_vpu_predicate_cache #(
    parameter int IndexBits = 8,
    parameter bit Enable = 1,
    parameter bit WideWord = 1
) (
    input logic clock,
    input logic reset,
    input logic clear,
    input logic [IndexBits-1:0] index,
    input logic fill,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [63:0] fill_data,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic hit,
    output logic [7:0] byte_value,
    output logic bit_value
);
  localparam int ShiftBits = WideWord ? 6 : 3;
  localparam int TagBits   = IndexBits > ShiftBits ? (IndexBits - ShiftBits) : 1;
  logic valid_q;
  logic [TagBits-1:0] tag_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] data_q;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [TagBits-1:0] idx_tag = TagBits'(index >> ShiftBits);
  wire [2:0] byte_sel = WideWord ? index[5:3] : 3'd0;

  assign hit = Enable && valid_q && tag_q == idx_tag;
  assign byte_value = data_q[byte_sel*8+:8];
  assign bit_value = byte_value[index[2:0]];

  always_ff @(posedge clock) begin
    if (reset || clear) begin
      valid_q <= 1'b0;
      tag_q <= '0;
      data_q <= '0;
    end else if (fill && Enable) begin
      valid_q <= 1'b1;
      tag_q <= idx_tag;
      data_q <= WideWord ? fill_data : {56'b0, fill_data[7:0]};
    end
  end
endmodule
