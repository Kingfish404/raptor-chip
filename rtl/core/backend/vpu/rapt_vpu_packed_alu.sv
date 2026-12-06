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
  // Broadcast before the datapath so all element widths share the same logic.
  logic [63:0] scalar_word;
  always_comb begin
    case (sew)
      0: scalar_word = {8{operand[7:0]}};
      1: scalar_word = {4{operand[15:0]}};
      2: scalar_word = {2{operand[31:0]}};
      default: scalar_word = operand;
    endcase
  end
  wire [63:0] rhs = broadcast ? scalar_word : operand;

  // A guard bit before each byte propagates carry within an element. At its
  // low byte it generates the subtract carry-in or kills the add carry-in.
  wire subtract_a = funct6 == 6'h03;
  wire subtract_b = funct6 == 6'h02;
  wire [71:0] add_a, add_b;
  wire [71:0] sum = add_a + add_b;
  wire [63:0] arithmetic;
  for (genvar k = 0; k < 8; k++) begin : g_byte
    wire first = (k == 0) || sew == 0 || (k % 2 == 0 && sew == 1) || (k % 4 == 0 && sew == 2);
    assign add_a[9*k+:9] = {vs2[8*k+:8] ^ {8{subtract_a}}, !first || subtract_a || subtract_b};
    assign add_b[9*k+:9] = {rhs[8*k+:8] ^ {8{subtract_b}}, first && (subtract_a || subtract_b)};
    assign arithmetic[8*k+:8] = sum[9*k+1+:8];
    wire unused_guard = sum[9*k];
  end

  logic [3:0][63:0] shifts, bit_values;
  logic [3:0][7:0] bits, enables, select_rhs;
  for (genvar s = 0; s < 4; s++) begin : g_sew
    localparam int Width = 8 << s;
    localparam int Lanes = 64 / Width;
    localparam int ShiftBits = $clog2(Width);
    for (genvar i = 0; i < Lanes; i++) begin : g_lane
      wire [Width-1:0] a = vs2[i*Width+:Width];
      wire [Width-1:0] b = rhs[i*Width+:Width];
      wire [ShiftBits-1:0] amount = b[ShiftBits-1:0];
      wire eq = a == b;
      // For opposite signs, the signed comparison favors the operand with its sign bit set.
      wire lt = a[Width-1] == b[Width-1] ? a < b : (a[Width-1] == funct6[0]);
      wire take_b = funct6 == 6'h17 ? predicate[i] : (funct6[1] ? lt : !lt);
      assign select_rhs[s][i*(Width/8)+:Width/8] = {(Width/8){take_b}};
      assign enables[s][i*(Width/8)+:Width/8] = {(Width/8){active_lanes[i]}};
      always_comb begin
        case (funct6[2:1])
          0: bits[s][i] = eq ^ funct6[0];
          1: bits[s][i] = lt;
          2: bits[s][i] = lt || eq;
          default: bits[s][i] = !lt && !eq;
        endcase
      end

      // Reverse the lane around a right shift for left shifts and rotates.
      wire left = funct6 == 6'h25 || (Zvbb && funct6 == 6'h15);
      wire rotate = Zvbb && (funct6 == 6'h14 || funct6 == 6'h15);
      wire [Width-1:0] reversed, shifted, reversed_shift;
      for (genvar j = 0; j < Width; j++) begin : g_reverse
        assign reversed[j] = a[Width-1-j];
        assign reversed_shift[j] = shifted[Width-1-j];
      end
      wire [Width-1:0] low = left ? reversed : a;
      wire [Width-1:0] high = rotate ? low : {Width{funct6 == 6'h29 && a[Width-1]}};
      assign shifted = Width'({high, low} >> amount);
      assign shifts[s][i*Width+:Width] = left ? reversed_shift : shifted;

      if (Zvbb) begin : g_bitmanip
        wire [Width-1:0] rev_bytes, rev_byte_bits;
        for (genvar j = 0; j < Width; j++) begin : g_byte_reverse
          assign rev_byte_bits[j] = a[8*(j/8)+7-j%8];
          assign rev_bytes[j] = reversed[8*(j/8)+7-j%8];
        end
        always_comb begin
          case (funct6)
            6'h30: bit_values[s][i*Width+:Width] = rev_byte_bits;
            6'h31: bit_values[s][i*Width+:Width] = rev_bytes;
            6'h32: bit_values[s][i*Width+:Width] = reversed;
            default: bit_values[s][i*Width+:Width] = '0;
          endcase
        end
      end else begin : g_no_bitmanip
        assign bit_values[s][i*Width+:Width] = '0;
      end
    end
    if (Lanes < 8) begin : g_unused
      assign bits[s][7:Lanes] = '0;
    end
  end
  logic [63:0] selected;
  for (genvar k = 0; k < 8; k++) begin : g_select
    assign selected[8*k+:8] = select_rhs[sew][k] ? rhs[8*k+:8] : vs2[8*k+:8];
  end
  always_comb begin
    case (funct6)
      6'h00, 6'h02, 6'h03: result = arithmetic;
      6'h04, 6'h05, 6'h06, 6'h07, 6'h17: result = selected;
      6'h09: result = vs2 & rhs;
      6'h0a: result = vs2 | rhs;
      6'h0b: result = vs2 ^ rhs;
      6'h01: result = Zvbb ? vs2 & ~rhs : '0;
      6'h14, 6'h15: result = Zvbb ? shifts[sew] : '0;
      6'h25, 6'h28, 6'h29: result = shifts[sew];
      default: result = bit_values[sew];
    endcase
  end
  assign comparison = bits[sew];
  assign byte_enable = enables[sew];
endmodule
