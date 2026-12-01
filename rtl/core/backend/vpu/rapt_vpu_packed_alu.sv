// A word of independent integer lanes. Fixed slices prevent shifts, carries
// and signed comparisons from crossing a SEW boundary.
module rapt_vpu_packed_alu #(
    parameter bit Zvbb = 0
) (
    input logic [5:0] funct6,
    input logic [1:0] sew,
    input logic [63:0] vs2,
    input logic [63:0] operand,
    input logic broadcast,
    input logic [7:0] predicate,
    input logic [7:0] active_lanes,
    output logic [63:0] result,
    output logic [7:0] comparison,
    output logic [7:0] byte_enable
);
  logic [3:0][63:0] words;
  logic [3:0][7:0] bits, enables;
  for (genvar s = 0; s < 4; s++) begin : g_sew
    localparam int Width = 8 << s;
    localparam int Lanes = 64 / Width;
    localparam int ShiftBits = $clog2(Width);
    for (genvar i = 0; i < Lanes; i++) begin : g_lane
      wire [Width-1:0] a = vs2[i*Width+:Width];
      wire [Width-1:0] b = broadcast ? operand[Width-1:0] : operand[i*Width+:Width];
      wire [ShiftBits-1:0] amount = b[ShiftBits-1:0];
      wire eq = a == b;
      // Odd min/max and ordered compare opcodes select signed ordering.
      wire lt = a[Width-1] == b[Width-1] ? a < b : (a[Width-1] == funct6[0]);
      logic [Width-1:0] bit_value;
      if (Zvbb) begin : g_bitmanip
        localparam int LaneBytes = Width / 8;
        logic [Width-1:0] rev_byte_bits, rev_bytes, rev_bits;
        wire [ShiftBits-1:0] ror_amt = (funct6 == 6'h15) ? (ShiftBits'(0) - amount) : amount;
        wire [Width-1:0] rot_out = Width'({a, a} >> ror_amt);
        for (genvar bit_i = 0; bit_i < Width; bit_i++) begin : g_bit
          localparam int ByteIdx = bit_i / 8;
          localparam int ByteBit = bit_i % 8;
          assign rev_byte_bits[bit_i] = a[8*ByteIdx+7-ByteBit];
          assign rev_bytes[bit_i] = a[8*(LaneBytes-1-ByteIdx)+ByteBit];
          assign rev_bits[bit_i] = a[Width-1-bit_i];
        end
        always_comb begin
          case (funct6)
            6'h01: bit_value = a & ~b;
            6'h14, 6'h15: bit_value = rot_out;
            6'h30: bit_value = rev_byte_bits;
            6'h31: bit_value = rev_bytes;
            6'h32: bit_value = rev_bits;
            default: bit_value = '0;
          endcase
        end
      end else begin : g_no_bitmanip
        assign bit_value = '0;
      end
      logic [Width-1:0] value;
      always_comb begin
        case (funct6)
          6'h00: value = a + b;
          6'h02: value = a - b;
          6'h03: value = b - a;
          6'h04, 6'h05: value = lt ? a : b;
          6'h06, 6'h07: value = lt ? b : a;
          6'h09: value = a & b;
          6'h0a: value = a | b;
          6'h0b: value = a ^ b;
          6'h17: value = predicate[i] ? b : a;
          6'h25: value = a << amount;
          6'h28: value = a >> amount;
          6'h29: value = $signed(a) >>> amount;
          default: value = bit_value;
        endcase
        case (funct6[2:1])
          0: bits[s][i] = eq ^ funct6[0];
          1: bits[s][i] = lt;
          2: bits[s][i] = lt || eq;
          default: bits[s][i] = !lt && !eq;
        endcase
      end
      assign words[s][i*Width+:Width] = value;
      assign enables[s][i*(Width/8)+:Width/8] = {(Width/8){active_lanes[i]}};
    end
    if (Lanes < 8) begin : g_unused
      assign bits[s][7:Lanes] = '0;
    end
  end
  assign result = words[sew];
  assign comparison = bits[sew];
  assign byte_enable = enables[sew];
endmodule
