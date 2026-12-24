// A word of independent integer lanes. Fixed slices prevent shifts, carries
// and signed comparisons from crossing a SEW boundary.
module rapt_vpu_packed_alu #(
    parameter bit Zvbb = 0
) (
    input logic [5:0] funct6,
    input logic [1:0] sew,
    input logic [1:0] dest_sew,
    input logic fixed_point,
    input logic [3:0] fixed_op,
    input logic [1:0] vxrm,
    input logic [63:0] vs2,
    input logic [63:0] operand,
    input logic broadcast,
    input logic [7:0] predicate,
    input logic [7:0] active_lanes,
    output logic [63:0] result,
    output logic [7:0] comparison,
    output logic [7:0] saturation,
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
  wire carry_op = !fixed_point && funct6[5:2] == 4'b0100;
  wire subtract_a = funct6 == 6'h03;
  wire subtract_b = fixed_point ? fixed_op[1]
      : (funct6 == 6'h02 || funct6 == 6'h12 || funct6 == 6'h13);
  wire [71:0] add_a, add_b;
  wire [71:0] sum = add_a + add_b;
  wire [63:0] arithmetic;
  for (genvar k = 0; k < 8; k++) begin : g_byte
    wire first = (k == 0) || sew == 0 || (k % 2 == 0 && sew == 1) || (k % 4 == 0 && sew == 2);
    wire lane_pred = sew == 2'd0 ? predicate[k]
        : sew == 2'd1 ? predicate[k / 2]
        : sew == 2'd2 ? predicate[k / 4] : predicate[0];
    wire eff_cin = carry_op ? (subtract_b ? !lane_pred : lane_pred) : (subtract_a || subtract_b);
    assign add_a[9*k+:9] = {vs2[8*k+:8] ^ {8{subtract_a}}, !first || eff_cin};
    assign add_b[9*k+:9] = {rhs[8*k+:8] ^ {8{subtract_b}}, first && eff_cin};
    assign arithmetic[8*k+:8] = sum[9*k+1+:8];
    wire unused_guard = sum[9*k];
  end

  logic [3:0][63:0] clz_word, ctz_word, pop_word;
  if (Zvbb) begin : g_zvbb_cnt
    logic [7:0][3:0] pop8;
    logic [7:0] nz8;
    logic [7:0][2:0] ctz8, clz8;
    for (genvar k = 0; k < 8; k++) begin : g_cnt8
      wire [7:0] bval = vs2[8*k+:8];
      assign pop8[k] = 4'($countones(bval));
      assign nz8[k] = |bval;
      always_comb begin
        ctz8[k] = 3'd0;
        clz8[k] = 3'd0;
        for (int b = 7; b >= 0; b--) begin
          if (bval[b]) ctz8[k] = 3'(b);
        end
        for (int b = 0; b < 8; b++) begin
          if (bval[b]) clz8[k] = 3'(7 - b);
        end
      end
      assign clz_word[0][8*k+:8] = nz8[k] ? {5'd0, clz8[k]} : 8'd8;
      assign ctz_word[0][8*k+:8] = nz8[k] ? {5'd0, ctz8[k]} : 8'd8;
      assign pop_word[0][8*k+:8] = {4'd0, pop8[k]};
    end
    logic [3:0][4:0] pop16;
    logic [3:0] nz16;
    logic [3:0][3:0] ctz16, clz16;
    for (genvar i = 0; i < 4; i++) begin : g_cnt16
      assign pop16[i] = {1'b0, pop8[2*i]} + {1'b0, pop8[2*i+1]};
      assign nz16[i] = nz8[2*i] || nz8[2*i+1];
      assign ctz16[i] = nz8[2*i] ? {1'b0, ctz8[2*i]} : {1'b1, ctz8[2*i+1]};
      assign clz16[i] = nz8[2*i+1] ? {1'b0, clz8[2*i+1]} : {1'b1, clz8[2*i]};
      assign clz_word[1][16*i+:16] = nz16[i] ? {12'd0, clz16[i]} : 16'd16;
      assign ctz_word[1][16*i+:16] = nz16[i] ? {12'd0, ctz16[i]} : 16'd16;
      assign pop_word[1][16*i+:16] = {11'd0, pop16[i]};
    end
    logic [1:0][5:0] pop32;
    logic [1:0] nz32;
    logic [1:0][4:0] ctz32, clz32;
    for (genvar i = 0; i < 2; i++) begin : g_cnt32
      assign pop32[i] = {1'b0, pop16[2*i]} + {1'b0, pop16[2*i+1]};
      assign nz32[i] = nz16[2*i] || nz16[2*i+1];
      assign ctz32[i] = nz16[2*i] ? {1'b0, ctz16[2*i]} : {1'b1, ctz16[2*i+1]};
      assign clz32[i] = nz16[2*i+1] ? {1'b0, clz16[2*i+1]} : {1'b1, clz16[2*i]};
      assign clz_word[2][32*i+:32] = nz32[i] ? {27'd0, clz32[i]} : 32'd32;
      assign ctz_word[2][32*i+:32] = nz32[i] ? {27'd0, ctz32[i]} : 32'd32;
      assign pop_word[2][32*i+:32] = {26'd0, pop32[i]};
    end
    wire [6:0] pop64 = {1'b0, pop32[0]} + {1'b0, pop32[1]};
    wire nz64 = nz32[0] || nz32[1];
    wire [5:0] ctz64 = nz32[0] ? {1'b0, ctz32[0]} : {1'b1, ctz32[1]};
    wire [5:0] clz64 = nz32[1] ? {1'b0, clz32[1]} : {1'b1, clz32[0]};
    assign clz_word[3] = nz64 ? {58'd0, clz64} : 64'd64;
    assign ctz_word[3] = nz64 ? {58'd0, ctz64} : 64'd64;
    assign pop_word[3] = {57'd0, pop64};
  end else begin : g_no_zvbb_cnt
    assign clz_word = '0;
    assign ctz_word = '0;
    assign pop_word = '0;
  end

  logic [3:0][63:0] shifts, bit_values, fixed_values;
  logic [3:0][7:0] saturated;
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

      // Recover the extra sum bit from the input and result signs. This
      // works for both addition and subtraction, including unsigned borrow.
      wire [Width-1:0] total = arithmetic[i*Width+:Width];
      wire as = a[Width-1];
      wire bs = b[Width-1];
      wire ts = total[Width-1];
      wire overflow = (as == (bs ^ fixed_op[1])) && (ts != as);
      wire carry = subtract_b ? (as == bs ? ts : bs) : (as == bs ? as : !ts);
      always_comb begin
        if (carry_op) bits[s][i] = carry;
        else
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
      wire sign_fill = fixed_point ? fixed_op[0] : funct6 == 6'h29;
      wire [Width-1:0] high = rotate ? low : {Width{sign_fill && a[Width-1]}};
      wire guard_bit;
      // Keep each lane's shifter local. Cross-lane resource sharing would
      // put write arbitration and saturation enables on the data inputs.
      logic [2*Width:0] shift_data;
      logic [Width-1:0] retained;
      always_comb begin
        shift_data = {high, low, 1'b0};
        retained = '1;
        for (int step = 0; step < ShiftBits; step++) begin
          if (amount[step]) begin
            shift_data = shift_data >> (1 << step);
            retained = retained << (1 << step);
          end
        end
      end
      assign {shifted, guard_bit} = shift_data[Width:0];
      assign shifts[s][i*Width+:Width] = left ? reversed_shift : shifted;

      wire extension = fixed_op[0] ? ts ^ overflow : carry;
      wire add_sat = fixed_op[0] ? overflow : carry;
      wire negative = fixed_op[0] ? as : fixed_op[1];
      wire [Width-1:0] limit = {negative == fixed_op[0], {(Width-1){!negative}}};

      // A right shift of zero discards nothing. The mask excludes the
      // rounding bit, which travels through the common barrel shifter.
      wire [Width-1:0] discarded = ~retained;
      wire sticky = fixed_op[3] && |((a << 1) & discarded);
      wire half = fixed_op[3] ? guard_bit : total[0];
      wire [Width-1:0] base = fixed_op[3] ? shifted : {extension, total[Width-1:1]};
      logic increment;
      always_comb begin
        case (vxrm)
          0: increment = half;
          1: increment = half && (sticky || base[0]);
          2: increment = 1'b0;
          default: increment = (half || sticky) && !base[0];
        endcase
      end
      wire [Width-1:0] rounded = base + Width'(increment);
      localparam int Half = Width / 2;
      wire sign_bit = fixed_op[0] && rounded[Half-1];
      wire clip_sat = fixed_op[3:1] == 3'b101
          && (rounded[Width-1:Half] != {Half{sign_bit}});
      wire clip_low = fixed_op[0] && rounded[Width-1];
      wire [Half-1:0] clip_limit = {clip_low == fixed_op[0], {(Half-1){!clip_low}}};
      wire sat_add = fixed_op[3:2] == 0;
      assign saturated[s][i] = sat_add ? add_sat : clip_sat;
      assign fixed_values[s][i*Width+:Width] = sat_add ? (add_sat ? limit : total)
          : clip_sat ? Width'(clip_limit) : rounded;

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
      assign saturated[s][7:Lanes] = '0;
    end
  end
  logic [63:0] selected;
  for (genvar k = 0; k < 8; k++) begin : g_select
    assign selected[8*k+:8] = select_rhs[sew][k] ? rhs[8*k+:8] : vs2[8*k+:8];
  end
  always_comb begin
    if (fixed_point) result = fixed_values[sew];
    else
      case (funct6)
        6'h00, 6'h02, 6'h03, 6'h10, 6'h12: result = arithmetic;
        6'h04, 6'h05, 6'h06, 6'h07, 6'h17: result = selected;
        6'h09: result = vs2 & rhs;
        6'h0a: result = vs2 | rhs;
        6'h0b: result = vs2 ^ rhs;
        6'h01: result = Zvbb ? vs2 & ~rhs : '0;
        6'h14, 6'h15: result = Zvbb ? shifts[sew] : '0;
        6'h25, 6'h28, 6'h29: result = shifts[sew];
        6'h34: result = Zvbb ? clz_word[sew] : '0;
        6'h35: result = Zvbb ? ctz_word[sew] : '0;
        6'h36: result = Zvbb ? pop_word[sew] : '0;
        default: result = bit_values[sew];
      endcase
  end
  assign comparison = bits[sew];
  assign byte_enable = enables[dest_sew];
  assign saturation = saturated[sew];
endmodule
