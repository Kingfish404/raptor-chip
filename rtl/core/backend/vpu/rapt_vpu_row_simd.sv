`include "rapt_sva.svh"

// Row-SIMD and packed-word integer execution cluster: packed ALU pair,
// widening/narrowing row resize, row slide, row mask scan, predicate row
// cache, SIMD multiply/MAC operand router, and 128-bit row VRF multiplexer.
module rapt_vpu_row_simd #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit OptimizeOperandReads = 1,
    parameter bit CachePredicate = 1,
    parameter bit PackLogic = 1,
    parameter bit RowGather = 1,
    parameter bit Zvbb = 0,
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input logic clock,
    input logic reset,
    input logic kill_valid,
    input logic [32+XLEN+11:0] row_cmd_in,
    input logic [26:0] row_dec_flags,
    input logic [XLEN+$clog2(VLEN)+IndexBits+12:0] row_csr_in,
    input logic [IndexBits+14:0] row_exec_in,
    input logic [127:0] op_a,
    input logic [127:0] op_b,
    input logic [127:0] op_old,
    input logic [136:0] elem_row_links,
    input logic [3*Banks+Banks*BankBits-1:0] row_bank_fb,
    input logic [Banks+Banks*RowBits+Banks*BankBits+Banks*(BankBits/8)-1:0] vrf_wr_snoop,
    input logic [20:0] row_state_oh,
    input logic gather_a_fire,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [36:0] row_ctrl_flags,
    output logic mul_stall,
    output logic [2*IndexBits+363:0] row_data_out,
    output logic [192:0] md_simd_req,
    output logic [3*Banks+2*Banks*RowBits+Banks*BankBits+Banks*(BankBits/8):0] row_vrf_out
);
  localparam bit RowSimd = PackLogic && (Banks == 2) && (BankBits == 64) && (VLEN == 128);
  localparam int HiBank  = Banks > 1 ? 1 : 0;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] insn;
  logic [XLEN-1:0] rs1;
  logic [3:0] d_fixed_op;
  logic [5:0] d_alu_op;
  logic [1:0] d_extend_shift;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {insn, rs1, d_fixed_op, d_alu_op, d_extend_shift} = row_cmd_in;

  /* verilator lint_off UNUSEDSIGNAL */
  wire d_integer, d_narrow, d_widen, d_wide_a, d_fixed, d_fraction, d_carry;
  wire d_muldiv, d_mac, d_merge, d_vs2, d_src_vector, d_mask_result, d_reduce;
  wire d_gather, d_slide, d_mask_scan, d_a_signed, d_b_signed, d_illegal, fp_recognized;
  wire d_mask_logic, d_mask_prefix, fp_slide1, fp_legal, d_extend, d_gather16;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {d_integer, d_narrow, d_widen, d_wide_a, d_fixed, d_fraction, d_carry, d_muldiv, d_mac,
          d_merge, d_vs2, d_src_vector, d_mask_result, d_reduce, d_gather, d_slide, d_mask_scan,
          d_a_signed, d_b_signed, d_illegal, fp_recognized, d_mask_logic, d_mask_prefix,
          fp_slide1, fp_legal, d_extend, d_gather16} = row_dec_flags;

  /* verilator lint_off UNUSEDSIGNAL */
  logic enabled_q, bad_group, vtype_vill;
  logic [7:0] vtype_low;
  logic [XLEN-1:0] vl;
  logic [$clog2(VLEN)-1:0] vstart;
  logic [1:0] vxrm;
  logic [IndexBits-1:0] element_vlmax;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {enabled_q, bad_group, vtype_vill, vtype_low, vl, vstart, vxrm, element_vlmax} =
      row_csr_in;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0] sew_q, a_size_q, g_d_size;
  logic [IndexBits-1:0] index_q;
  logic packed_q;
  logic [7:0] packed_predicate_q;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {sew_q, a_size_q, g_d_size, index_q, packed_q, packed_predicate_q} = row_exec_in;

  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] row_a_hi_q = op_a[127:64];
  wire [63:0] a_q = op_a[63:0];
  wire [63:0] row_b_hi_q = op_b[127:64];
  wire [63:0] b_q = op_b[63:0];
  wire [63:0] row_old_hi_q = op_old[127:64];
  wire [63:0] old_q = op_old[63:0];
  logic md_simd_rsp_valid;
  logic [63:0] md_simd_result, gather_index;
  logic [7:0] md_simd_saturated;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {md_simd_rsp_valid, md_simd_result, md_simd_saturated, gather_index} = elem_row_links;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [Banks-1:0] bank_rd_ready, bank_wr_ready, bank_rsp_valid;
  logic [Banks-1:0][BankBits-1:0] bank_rdata;
  logic [Banks-1:0] vrf_wr_valid;
  logic [Banks-1:0][RowBits-1:0] vrf_wr_row;
  logic [Banks-1:0][BankBits-1:0] vrf_wr_wdata;
  logic [Banks-1:0][BankBits/8-1:0] vrf_wr_be;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {bank_rd_ready, bank_wr_ready, bank_rsp_valid, bank_rdata} = row_bank_fb;
  assign {vrf_wr_valid, vrf_wr_row, vrf_wr_wdata, vrf_wr_be} = vrf_wr_snoop;

  /* verilator lint_off UNUSEDSIGNAL */
  wire in_decode, in_row_mask_req, in_row_mask_rsp, in_row_fill;
  wire in_row_a_req, in_row_b_req, in_row_old_req, in_row_write;
  wire in_row_mul_lo, in_row_mul_hi, in_row_mul_old, in_row_mul_drain;
  wire in_row_resize, in_row_reduce, in_row_fold, in_row_slide_next;
  wire in_row_cmp_old_req, in_row_scan_rsp;
  wire in_row_gather_hi, in_row_gather_exec, in_row_gather_wb;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {in_decode, in_row_mask_req, in_row_mask_rsp, in_row_fill, in_row_a_req,
          in_row_b_req, in_row_old_req, in_row_write, in_row_mul_lo, in_row_mul_hi, in_row_mul_old,
          in_row_mul_drain, in_row_resize, in_row_reduce, in_row_fold, in_row_slide_next,
          in_row_cmp_old_req, in_row_scan_rsp, in_row_gather_hi,
          in_row_gather_exec, in_row_gather_wb} = row_state_oh;

  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] bank_lo64 = 64'(bank_rdata[0]);
  wire [63:0] bank_hi64 = 64'(bank_rdata[HiBank]);
  /* verilator lint_on UNUSEDSIGNAL */

  logic packed_op, packed_old;
  logic [3:0] packed_count;
  logic [7:0] packed_range, packed_predicate, packed_enable;
  logic [7:0] packed_compare, packed_compare_mask, packed_mask_data, packed_byte_enable;
  logic [63:0] packed_result, seed_word, mul_src_lo, mul_src_hi;
  logic [7:0] seed_be, row_scan_value;
  logic [IndexBits-1:0] next_word, next_row_index;
  logic md_simd_valid, row_vrf_access;
  logic [63:0] md_simd_a, md_simd_b, md_simd_addend;
  logic [Banks-1:0] row_vrf_rd_valid, row_vrf_wr_valid, row_vrf_rsp_ready;
  logic [Banks-1:0][RowBits-1:0] row_vrf_rd_row, row_vrf_wr_row;
  logic [Banks-1:0][BankBits-1:0] row_vrf_wdata;
  logic [Banks-1:0][BankBits/8-1:0] row_vrf_be;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0] row_pred_lo, row_pred_hi, packed_compare_hi, packed_enable_hi;
  logic [63:0] packed_result_hi;
  logic [7:0] packed_byte_enable_hi;
  logic [127:0] v0_row_cache_q;
  logic v0_cache_valid_q;
  logic row_scan_missing;
  logic [63:0] mul_res_lo_q;
  logic [IndexBits-1:0] mul_wb_index_q;
  logic mul_wb_hi_q;
  logic narrow_hi_q;
  logic [2:0] gather_src_q;
  logic [1:0] fold_q;
  logic [63:0] narrow_result;
  logic [127:0] wide_a, wide_b, gather_result_q;
  logic [7:0] sat_lo, sat_hi;
  logic upper_source_half;
  wire [2:0] row_offset = 3'((int'(index_q) << sew_q) >> 4);
  /* verilator lint_on UNUSEDSIGNAL */

  // Common word/row operations. The row scheduler also handles fixed point and resizing.
  always_comb begin
    packed_op = 1'b0;
    if (PackLogic && VLEN >= 64 && d_integer && !d_narrow && !d_widen && !d_fixed) begin
      if (insn[14:12] inside {3'd0, 3'd3, 3'd4}) begin
        case (d_alu_op)
          6'h00, 6'h02, 6'h03, 6'h04, 6'h05, 6'h06, 6'h07, 6'h09, 6'h0a, 6'h0b,
          6'h10, 6'h11, 6'h12, 6'h13, 6'h17, 6'h18, 6'h19, 6'h1a, 6'h1b, 6'h1c,
          6'h1d, 6'h1e, 6'h1f, 6'h25, 6'h28, 6'h29:
            packed_op = 1'b1;
          6'h01, 6'h14, 6'h15:
            packed_op = Zvbb;
          default: packed_op = 1'b0;
        endcase
      end else if (Zvbb && insn[14:12] == 3'd2 && insn[31:26] == 6'h12) begin
        packed_op = d_alu_op inside {6'h30, 6'h31, 6'h32, 6'h34, 6'h35, 6'h36};
      end
    end
  end

  wire row_fixed_op = RowSimd && d_integer && d_fixed && !d_fraction && !fp_recognized;
  wire row_simd_alu_op = RowSimd && packed_op && !fp_recognized;
  wire row_mul_op = RowSimd && d_integer && d_muldiv && !fp_recognized
      && (d_widen || d_mac || insn[28]);
  wire row_resize_op = RowSimd && d_integer && !fp_recognized
      && (d_narrow || d_extend || (d_widen && !d_muldiv));
  wire row_reduce_op = RowSimd && d_reduce && insn[13];
  wire row_gather_op = RowSimd && d_gather && !d_src_vector;
  wire row_gather_vv_op = RowSimd && RowGather && d_gather && d_src_vector;
  wire read_b_first = row_reduce_op || (row_resize_op && d_src_vector) || row_gather_vv_op;
  wire row_b_ready = read_b_first || !d_vs2 || (&bank_rsp_valid);
  wire row_slide_op = RowSimd && (d_slide || fp_slide1);
  wire slide_pair = row_slide_op && !vtype_low[2] && vtype_low[1:0] != 0;
  wire mask_byte_aligned = (vstart == 0) && (vl[2:0] == 3'd0) && (vl <= XLEN'(VLEN));
  wire row_mask_logic_op = RowSimd && d_integer && d_mask_logic && !d_mask_prefix
      && !fp_recognized && mask_byte_aligned;
  wire row_mask_prefix_op = RowSimd && d_integer && d_mask_prefix && !fp_recognized
      && mask_byte_aligned && insn[25];
  wire row_one_shot = row_mask_logic_op || row_mask_prefix_op;
  wire row_simd_op = row_simd_alu_op || row_mul_op || row_resize_op || row_fixed_op
      || row_gather_op || row_gather_vv_op || row_slide_op || row_reduce_op || row_one_shot;
  wire word_simd_op = !RowSimd && packed_op;
  // Only incomplete destination bytes need a read/modify/write. A legal overlapping
  // source starts at vd, so its first row is consumed before these writes can touch it.
  wire cmp_read_old = d_mask_result && !d_mask_logic
      && (!insn[25] || vtype_low[4] || vstart != 0 || vl[2:0] != 0);
  wire gather_in_range = gather_index < 64'(element_vlmax);
  wire row_scan_decode = RowSimd && in_decode && enabled_q && !d_illegal && d_mask_scan;
  wire scan_illegal = vtype_vill || vstart != 0 || vl > XLEN'(VLEN);
  /* verilator lint_off UNUSEDSIGNAL */
  wire scan_needs_v0 = !insn[25] && insn[24:20] != 0;
  /* verilator lint_on UNUSEDSIGNAL */
  wire scan_read_v0 = scan_needs_v0 && !v0_cache_valid_q;
  wire row_single_source = !row_gather_vv_op && (!d_vs2 || !d_src_vector
      || (OptimizeOperandReads && insn[24:20] == insn[19:15]));
  wire three_reads = d_mac && !row_single_source;
  assign packed_count = 4'd8 >> sew_q;
  assign next_word = index_q + IndexBits'(packed_count);
  assign next_row_index = index_q + (IndexBits'(packed_count) << 1);
  wire [IndexBits-1:0] mul_wb_next_index = mul_wb_index_q + (IndexBits'(packed_count) << 1);
  wire row_more = !row_one_shot && XLEN'(next_row_index) < vl;
  // Scan the complete source group even for short vl and restarted gathers.
  // Fractional groups occupy one row. The crossbar bounds their byte lanes.
  wire [2:0] gather_last_src = vtype_low[2] ? 3'd0 : 3'((4'd1 << vtype_low[1:0]) - 4'd1);
  wire gather_more_src = gather_src_q != gather_last_src;
  // On the final vs2 beat prefetch the next row of indices. Its response
  // overlaps writeback, so the first vs2 read can issue without a bubble.
  wire gather_next_idx = in_row_gather_wb || (in_row_gather_exec && !gather_more_src);
  wire [IndexBits-1:0] gather_base = gather_next_idx ? next_row_index : index_q;
  wire gather_need_hi = d_gather16 && sew_q == 2'd0
      && XLEN'(gather_base | IndexBits'(8)) < vl;
  wire row_gather_wb_done = in_row_gather_wb && (&bank_wr_ready) && !row_more;
  wire in_row_mul = RowSimd
      && (in_row_mul_lo || in_row_mul_hi || in_row_mul_old || in_row_mul_drain);
  wire row_mul_write = in_row_mul && md_simd_rsp_valid && mul_wb_hi_q;
  // Prefetch k+1 together with the current half-word. A read conflict
  // inserts a bubble at the multiplier input but older products still drain.
  // A blocked write instead freezes the pipeline, including the VRF response.
  wire one_read = !d_mac && row_single_source;
  wire mul_prefetch = row_more && ((in_row_mul_lo && !one_read) || in_row_mul_hi
      || in_row_mul_old);
  wire mul_operand_valid = (&bank_rsp_valid) || (in_row_mul_hi && (one_read || !row_more));
  assign mul_stall = row_mul_write && !(&bank_wr_ready);
  wire mul_step = !mul_stall && mul_operand_valid && (!mul_prefetch || (&bank_rd_ready));
  // Read responses in ROW_MUL_HI and ROW_MUL_OLD belong to k+1 while index_q
  // still points to k; writeback uses mul_wb_index_q independently.
  wire next_operand = in_row_mul_hi || in_row_mul_old;

  wire [IndexBits-1:0] be_index = (RowSimd && row_mul_op) ? mul_wb_index_q : index_q;
  for (genvar i = 0; i < 8; i++) begin : g_range
    wire [IndexBits-1:0] lane = be_index | IndexBits'(i);
    assign packed_range[i] = i < packed_count && lane >= IndexBits'(vstart)
        && lane < IndexBits'(vl);
  end
  assign packed_predicate = RowSimd ? row_pred_lo : (insn[25] ? 8'hff : packed_predicate_q);
  assign packed_enable = packed_range & ((d_merge || d_carry) ? 8'hff : packed_predicate);
  assign packed_compare_mask = packed_enable << index_q[2:0];
  assign packed_old = packed_q && d_mask_result
      && (sew_q != 0 || !insn[25] || packed_range != 8'hff);
  assign packed_mask_data = (old_q[7:0] & ~packed_compare_mask)
      | ((packed_compare << index_q[2:0]) & packed_compare_mask);

  wire [63:0] narrow_half = (upper_source_half ^ next_operand) ? bank_hi64 : bank_lo64;
  assign mul_src_lo = d_widen ? {32'd0, narrow_half[31:0]} : bank_lo64;
  assign mul_src_hi = d_widen ? {32'd0, narrow_half[63:32]} : bank_hi64;
  wire need_high = d_narrow && !narrow_hi_q && XLEN'(next_word) < vl;
  wire [1:0] packed_sew = RowSimd && d_narrow ? a_size_q : sew_q;

  // A source-free row fill selects the broadcast operand in every enabled lane.
  // Share the multiplier's scalar broadcast across both row ALUs and all four lane widths.
  logic [63:0] scalar_b_bcast;
  // Accumulate one partial result per lane across rows, then halve the
  // number of partials each cycle using the same packed ALU. AND, OR, min
  // and max are idempotent. Only sum and XOR need zero in the other lanes.
  logic [63:0] fold_rhs;
  wire [2:0] reduce_op = insn[28:26];
  wire seed_once = reduce_op == 0 || reduce_op == 3;
  assign seed_be = (8'd1 << (1 << sew_q)) - 1'b1;
  wire [5:0] reduce_funct = {2'b00, !reduce_op[2] && reduce_op != 0, reduce_op};
  always_comb begin
    case (fold_q)
      3: fold_rhs = row_a_hi_q;
      2: fold_rhs = {32'd0, a_q[63:32]};
      1: fold_rhs = {48'd0, a_q[31:16]};
      default: fold_rhs = {56'd0, a_q[15:8]};
    endcase
    case (sew_q)
      0: seed_word = {8{bank_lo64[7:0]}};
      1: seed_word = {4{bank_lo64[15:0]}};
      2: seed_word = {2{bank_lo64[31:0]}};
      default: seed_word = bank_lo64;
    endcase
  end
  wire fold_done = in_row_fold && fold_q == sew_q;
  wire [5:0] packed_funct = row_gather_op ? 6'h17 : row_reduce_op ? reduce_funct
      : d_extend ? 6'h0a : d_alu_op;
  wire expand_a = row_resize_op && ((d_widen && !d_wide_a) || d_extend);
  wire packed_bank_a = RowSimd && !row_reduce_op && (row_single_source || row_resize_op);
  wire [63:0] packed_vs2_lo = expand_a ? wide_a[63:0] : packed_bank_a ? bank_lo64 : a_q;
  wire [63:0] packed_op_lo = in_row_fold ? fold_rhs : row_resize_op ? wide_b[63:0]
      : RowSimd && d_src_vector ? bank_lo64 : scalar_b_bcast;
  rapt_vpu_packed_alu #(
      .Zvbb(Zvbb)
  ) u_packed_alu (
      .funct6(packed_funct),
      .sew(packed_sew),
      .dest_sew(sew_q),
      .fixed_point(row_fixed_op),
      .fixed_op(d_fixed_op),
      .vxrm(vxrm),
      .saturation(sat_lo),
      .vs2(packed_vs2_lo),
      .operand(packed_op_lo),
      .broadcast(!RowSimd && !d_src_vector),
      .predicate(d_carry && insn[25] ? 8'h00 : packed_predicate),
      .active_lanes(packed_enable),
      .result(packed_result),
      .comparison(packed_compare),
      .byte_enable(packed_byte_enable)
  );

  wire row_decode_legal = in_decode && enabled_q
      && ((!d_illegal && !fp_recognized) || (fp_slide1 && fp_legal))
      && row_simd_op && !vtype_vill && !bad_group;
  /* verilator lint_off UNUSEDSIGNAL */
  wire row_decode_start = row_decode_legal && XLEN'(vstart) < vl;
  /* verilator lint_on UNUSEDSIGNAL */
  // Issue the first source read during decode when vstart=0 and predicate is ready.
  wire row_first_read = row_decode_legal && XLEN'(vstart) < vl && vstart == 0
      && (insn[25] || v0_cache_valid_q)
      && !row_gather_op && !slide_pair && !cmp_read_old && (d_vs2 || d_src_vector);
  wire row_decode_zero = row_decode_legal && XLEN'(vstart) >= vl;
  wire row_fill_done = RowSimd && in_row_fill && (&bank_wr_ready) && XLEN'(next_row_index) >= vl;
  wire row_write_done = RowSimd && in_row_write && (&bank_rsp_valid)
      && (&bank_wr_ready) && !row_more;
  wire row_mul_write_done = row_mul_write && (&bank_wr_ready) && XLEN'(mul_wb_next_index) >= vl;
  wire resize_fire = in_row_resize && (&bank_rsp_valid) && (&bank_wr_ready);
  wire resize_done = resize_fire && !need_high && !row_more;

  // The narrow ALU consumes half a destination row. Join the two banks'
  // saturation flags in destination order before applying the predicate.
  wire [7:0] narrow_sat = sat_lo | (sat_hi << (packed_count >> 1));
  wire [7:0] narrow_active = narrow_hi_q ? packed_enable_hi : packed_enable;
  wire fixed_sat = d_narrow ? |(narrow_sat & narrow_active)
      : |(sat_lo & packed_enable) || |(sat_hi & packed_enable_hi);
  wire mul_sat = d_fraction && in_row_mul && md_simd_rsp_valid && !mul_stall
      && |(md_simd_saturated & (mul_wb_hi_q ? packed_enable_hi : packed_enable));
  wire row_sat = mul_sat || (row_fixed_op && fixed_sat
      && (resize_fire || (in_row_write && (&bank_rsp_valid) && (&bank_wr_ready))));

  if (RowSimd) begin : g_row_simd
    wire [IndexBits-1:0] be_next_word = be_index + IndexBits'(packed_count);
    logic [7:0] packed_range_hi;
    for (genvar i = 0; i < 8; i++) begin : g_range_hi
      wire [IndexBits-1:0] lane_hi = be_next_word | IndexBits'(i);
      assign packed_range_hi[i] = i < packed_count && lane_hi >= IndexBits'(vstart)
          && lane_hi < IndexBits'(vl);
    end
    // Select at most 16 mask bits. Only the byte pair selector spans the row.
    wire [7:0][15:0] mask_pairs = v0_row_cache_q;
    wire [15:0] pair = mask_pairs[be_index[6:4]];
    wire [7:0] mask_byte = be_index[3] ? pair[15:8] : pair[7:0];
    wire [3:0] nibble = be_index[2] ? mask_byte[7:4] : mask_byte[3:0];
    wire [1:0] two_bits = be_index[1] ? nibble[3:2] : nibble[1:0];
    always_comb begin
      case (sew_q)
        2'd0: {row_pred_hi, row_pred_lo} = pair;
        2'd1: {row_pred_hi, row_pred_lo} = {4'd0, mask_byte[7:4], 4'd0, mask_byte[3:0]};
        2'd2: {row_pred_hi, row_pred_lo} = {6'd0, nibble[3:2], 6'd0, nibble[1:0]};
        default: {row_pred_hi, row_pred_lo} = {7'd0, two_bits[1], 7'd0, two_bits[0]};
      endcase
      if (insn[25]) {row_pred_hi, row_pred_lo} = '1;
    end
    assign packed_enable_hi = packed_range_hi & ((d_merge || d_carry) ? 8'hff : row_pred_hi);
    wire [63:0] packed_vs2_hi = expand_a ? wide_a[127:64] : packed_bank_a ? bank_hi64 : row_a_hi_q;
    wire [63:0] packed_op_hi = row_resize_op ? wide_b[127:64]
        : d_src_vector ? bank_hi64 : scalar_b_bcast;
    rapt_vpu_packed_alu #(
        .Zvbb(Zvbb)
    ) u_packed_alu_hi (
        .funct6(packed_funct),
        .sew(packed_sew),
        .dest_sew(sew_q),
        .fixed_point(row_fixed_op),
        .fixed_op(d_fixed_op),
        .vxrm(vxrm),
        .saturation(sat_hi),
        .vs2(packed_vs2_hi),
        .operand(packed_op_hi),
        .broadcast(1'b0),
        .predicate(d_carry && insn[25] ? 8'h00 : row_pred_hi),
        .active_lanes(packed_enable_hi),
        .result(packed_result_hi),
        .comparison(packed_compare_hi),
        .byte_enable(packed_byte_enable_hi)
    );
    always_comb begin
      case (vtype_low[4:3])
        2'd0: scalar_b_bcast = {8{b_q[7:0]}};
        2'd1: scalar_b_bcast = {4{b_q[15:0]}};
        2'd2: scalar_b_bcast = {2{b_q[31:0]}};
        default: scalar_b_bcast = b_q;
      endcase
    end
    assign md_simd_valid = (in_row_mul_lo || in_row_mul_hi) && mul_step;
    always_comb begin
      if (in_row_mul_lo) begin
        if (d_mac) begin
          md_simd_a = !insn[28] ? bank_lo64 : a_q;
          md_simd_b = d_src_vector ? b_q : scalar_b_bcast;
          md_simd_addend = insn[28] ? bank_lo64 : a_q;
        end else begin
          md_simd_a = row_single_source ? mul_src_lo : a_q;
          md_simd_b = d_src_vector ? mul_src_lo : scalar_b_bcast;
          md_simd_addend = 64'd0;
        end
      end else begin
        if (d_mac) begin
          md_simd_a = !insn[28] ? row_old_hi_q : row_a_hi_q;
          md_simd_b = d_src_vector ? row_b_hi_q : scalar_b_bcast;
          md_simd_addend = insn[28] ? row_old_hi_q : row_a_hi_q;
        end else begin
          md_simd_a = row_a_hi_q;
          md_simd_b = d_src_vector ? row_b_hi_q : scalar_b_bcast;
          md_simd_addend = 64'd0;
        end
      end
    end
    rapt_vpu_resize_row u_resize_row (
        .sew(d_extend ? a_size_q : vtype_low[4:3]),
        .signed_a(d_a_signed),
        .signed_b(d_b_signed),
        .extend(d_extend),
        .extend_shift(d_extend_shift),
        .extend_sub(row_offset[1:0]),
        .half_a(narrow_half),
        .half_b(d_src_vector ? row_b_hi_q : scalar_b_bcast),
        .result({packed_result_hi, packed_result}),
        .wide_a(wide_a),
        .wide_b(wide_b),
        .narrow_result(narrow_result)
    );
    if (RowGather) begin : g_gather_row
      // The arbiter holds the response if the paired read is blocked.
      // Advance both the counter and accumulator on the same handshake.
      wire gather_capture = in_row_gather_exec && (&bank_rsp_valid)
          && ((!gather_more_src && !row_more) || (&bank_rd_ready));
      always_ff @(posedge clock) begin
        if (reset || row_decode_start) gather_src_q <= '0;
        else if (gather_capture) gather_src_q <= gather_more_src ? gather_src_q + 3'd1 : 3'd0;
      end
      rapt_vpu_gather_row u_gather_row (
          .clock(clock),
          .reset(reset),
          .capture(gather_capture),
          .gather16(d_gather16),
          .sew(sew_q),
          .vlmax(element_vlmax),
          .cur_src_row(gather_src_q),
          .idx_part(index_q[2:1]),
          .src_row({bank_hi64, bank_lo64}),
          .idx_row(op_a),
          .idx_hi(op_b),
          .result_q(gather_result_q)
      );
    end else begin : g_no_gather_row
      assign gather_src_q = '0;
      assign gather_result_q = '0;
    end

    always_ff @(posedge clock) begin
      if (reset) begin
        mul_res_lo_q <= '0;
        mul_wb_index_q <= '0;
        mul_wb_hi_q <= 1'b0;
        narrow_hi_q <= 1'b0;
        fold_q <= 2'd0;
      end else begin
        if (row_decode_start) begin
          mul_wb_index_q <= IndexBits'(vstart) & ~(IndexBits'(15) >> g_d_size);
          mul_wb_hi_q <= 1'b0;
        end
        if (in_row_reduce && (&bank_rsp_valid) && !row_more) fold_q <= 2'd3;
        else if (in_row_fold && !fold_done) fold_q <= fold_q - 1'b1;
        if (resize_fire) begin
          narrow_hi_q <= need_high;
          if (need_high) mul_res_lo_q <= narrow_result;
        end
        if (in_row_mul && md_simd_rsp_valid) begin
          if (!mul_wb_hi_q) begin
            mul_res_lo_q <= md_simd_result;
            mul_wb_hi_q <= 1'b1;
          end else if (&bank_wr_ready) begin
            mul_wb_hi_q <= 1'b0;
            mul_wb_index_q <= mul_wb_next_index;
          end
        end
      end
    end
  end else begin : g_no_row_simd
    assign scalar_b_bcast = b_q;
    assign row_pred_lo = 8'hff;
    assign row_pred_hi = 8'hff;
    assign packed_compare_hi = 8'd0;
    assign packed_enable_hi = 8'd0;
    assign packed_result_hi = 64'd0;
    assign packed_byte_enable_hi = 8'd0;
    assign md_simd_valid = 1'b0;
    assign md_simd_a = 64'd0;
    assign md_simd_b = 64'd0;
    assign md_simd_addend = 64'd0;
    assign wide_a = '0;
    assign wide_b = '0;
    assign narrow_result = '0;
    assign sat_hi = '0;
    assign mul_res_lo_q = '0;
    assign mul_wb_index_q = '0;
    assign mul_wb_hi_q = 1'b0;
    assign narrow_hi_q = 1'b0;
    assign gather_src_q = '0;
    assign gather_result_q = '0;
    assign fold_q = 2'd0;
  end

  // Decode owns the idle row port. Legality qualifies the request, outside the ready path.
  assign row_vrf_access = RowSimd
      && (in_row_mask_req || in_row_mask_rsp || in_row_fill
          || in_row_a_req || in_row_b_req || in_row_old_req
          || in_row_write || in_row_mul_lo || in_row_mul_hi
          || in_row_mul_old || in_row_mul_drain
          || in_row_resize || in_row_reduce || in_row_fold
          || in_row_slide_next || in_row_cmp_old_req || in_row_scan_rsp
          || in_row_gather_hi || in_row_gather_exec || in_row_gather_wb || in_decode);
  if (RowSimd) begin : g_row_vrf_mux
    wire row_vrf_write = in_row_fill
        || (in_row_resize && (&bank_rsp_valid) && !need_high)
        || (in_row_write && (&bank_rsp_valid))
        || (in_row_gather_wb && (!row_more || (&bank_rsp_valid)))
        || row_mul_write || fold_done;
    wire scan_read = row_scan_decode && !scan_illegal && vl != 0;
    wire row_decode_read = scan_read || row_first_read;
    wire [2:0] mul_wb_offset = 3'((int'(mul_wb_index_q) << sew_q) >> 4);
    // Overlap row writebacks on the write port with next-row operand prefetches
    // on the independent read port.
    wire row_write_prefetch = in_row_write && (&bank_rsp_valid) && row_more && !cmp_read_old;
    wire resize_prefetch = in_row_resize && (&bank_rsp_valid) && (need_high || row_more);
    wire prefetch_a = in_row_mul_lo || (one_read && in_row_mul_hi);
    wire prefetch_b = !row_single_source && in_row_mul_hi;
    assign upper_source_half = d_extend
        ? (d_extend_shift == 2'd3 ? row_offset[2]
            : d_extend_shift == 2'd2 ? row_offset[1] : row_offset[0])
        : row_offset[0];
    wire row_prefetch_next = in_row_write || in_row_reduce || gather_next_idx
        || (in_row_resize && !need_high)
        || in_row_mul_lo || in_row_mul_hi || in_row_mul_old;
    wire [2:0] read_offset = row_offset + 3'(row_prefetch_next);
    wire [2:0] a_offset = row_one_shot ? 3'd0
        : d_narrow ? {read_offset[1:0], in_row_resize ? need_high : narrow_hi_q}
        : d_extend ? (read_offset >> d_extend_shift)
        : d_widen && !d_wide_a ? read_offset >> 1 : read_offset;
    // Eight 16-bit indices per register, independent of data SEW. A
    // two-register e8 index pair always starts on an even register.
    wire [2:0] b_offset = row_one_shot ? 3'd0 : d_gather16 ? gather_base[5:3]
        : d_widen ? read_offset >> 1 : read_offset;
    // Write a fixed pair of byte lanes in the mask register. SEW selects the
    // 16/8/4/2 consecutive compare bits supplied by this pair of ALUs.
    logic [3:0][15:0] cmp_values, cmp_enables;
    for (genvar s = 0; s < 4; s++) begin : g_cmp_sew
      localparam int Lanes = 16 >> s;
      for (genvar b = 0; b < 16; b++) begin : g_bit
        localparam int Lane = b % (Lanes / 2);
        wire select_group = (index_q[3:0] >> (4 - s)) == 4'(b / Lanes);
        if ((b % Lanes) < Lanes / 2) begin : g_low
          assign cmp_values[s][b] = packed_compare[Lane];
          assign cmp_enables[s][b] = select_group && packed_enable[Lane];
        end else begin : g_high
          assign cmp_values[s][b] = packed_compare_hi[Lane];
          assign cmp_enables[s][b] = select_group && packed_enable_hi[Lane];
        end
      end
    end
    wire [15:0] cmp_enable = cmp_enables[sew_q];
    wire [15:0] cmp_pair = (cmp_values[sew_q] & cmp_enable) | (old_q[15:0] & ~cmp_enable);
    logic [15:0] cmp_be;
    for (genvar p = 0; p < 8; p++) begin : g_pair
      assign cmp_be[p*2+:2] = index_q[6:4] == 3'(p) ? {|cmp_enable[15:8], |cmp_enable[7:0]} : 0;
    end
    rapt_vpu_mask_scan_row u_row_scan (
        .source({bank_hi64, bank_lo64}),
        .predicate(scan_needs_v0 ? v0_row_cache_q : '1),
        .vl(8'(vl)),
        .first(insn[15]),
        .value(row_scan_value),
        .missing(row_scan_missing)
    );
    // Byte-aligned 128-bit mask logical (vmand..vmxnor) and 2-level byte-tree
    // mask prefix (vmsbf/vmsof/vmsif) without a 128-bit carry chain or bit merge.
    wire [127:0] bank_row128 = {bank_hi64, bank_lo64};
    wire [127:0] ml_a = row_single_source ? bank_row128 : {row_a_hi_q, a_q};
    wire [127:0] ml_b = bank_row128;
    logic [127:0] ml_raw, pfx_raw;
    logic [15:0] one_shot_be, pfx_bnz;
    for (genvar k = 0; k < 16; k++) begin : g_mask_byte_en
      assign one_shot_be[k] = 5'(k) < vl[7:3];
      assign pfx_bnz[k] = one_shot_be[k] && (|bank_row128[8*k+:8]);
    end
    always_comb begin
      case (insn[28:26])
        3'd0: ml_raw = ml_a & ~ml_b;
        3'd1: ml_raw = ml_a & ml_b;
        3'd2: ml_raw = ml_a | ml_b;
        3'd3: ml_raw = ml_a ^ ml_b;
        3'd4: ml_raw = ml_a | ~ml_b;
        3'd5: ml_raw = ~(ml_a & ml_b);
        3'd6: ml_raw = ~(ml_a | ml_b);
        default: ml_raw = ~(ml_a ^ ml_b);
      endcase
    end
    for (genvar k = 0; k < 16; k++) begin : g_pfx_byte
      wire prior_nz;
      if (k == 0) begin : g_p0
        assign prior_nz = 1'b0;
      end else begin : g_pn
        assign prior_nz = |pfx_bnz[k-1:0];
      end
      wire [7:0] b = bank_row128[8*k+:8];
      wire [7:0] bm1 = b - 8'd1;
      wire [7:0] b_before = bm1 & ~b;
      wire [7:0] b_incl = bm1 ^ b;
      wire [7:0] b_only = b_incl & ~b_before;
      wire [7:0] b_sel = insn[16:15] == 2'd1 ? b_before
          : insn[16:15] == 2'd2 ? b_only : b_incl;
      assign pfx_raw[8*k+:8] = prior_nz ? 8'h00
          : pfx_bnz[k] ? b_sel
          : (insn[16:15] == 2'd2 ? 8'h00 : 8'hff);
    end
    wire [127:0] one_shot_wdata = row_mask_prefix_op ? pfx_raw : ml_raw;

    logic [2:0] slide_offset;
    logic [127:0] slide_data;
    logic [15:0] slide_enable;
    // Single-register groups rotate the current row. Larger groups read
    // the first pair, then reuse the upper row while prefetching its successor.
    rapt_vpu_slide_row #(
        .XLEN(XLEN)
    ) u_slide_row (
        .clock(clock),
        .start(in_decode && row_slide_op),
        .up(!insn[26]),
        .single(insn[14:12] == 6 || fp_slide1),
        .offset(insn[14:12] == 3 ? XLEN'(insn[19:15]) : rs1),
        .sew(vtype_low[4:3]),
        .vl(8'(vl)),
        .vlmax(8'(element_vlmax)),
        .row_index(row_offset),
        .lookahead(in_row_write ? 2'd2 : 2'(in_row_slide_next)),
        .prior(slide_pair ? {row_a_hi_q, a_q} : {bank_hi64, bank_lo64}),
        .current({bank_hi64, bank_lo64}),
        .scalar_word(scalar_b_bcast),
        .source_row(slide_offset),
        .data(slide_data),
        .enable(slide_enable)
    );
    wire gather_first_read = (in_row_a_req && row_gather_vv_op) || in_row_gather_wb;
    logic [RowBits-1:0] simd_rd_row;
    // All legal register groups are naturally aligned to their register count.
    wire [RowBits-1:0] a_row = RowBits'(insn[24:20])
        | RowBits'(row_slide_op ? slide_offset : a_offset);
    wire [RowBits-1:0] b_row = RowBits'(insn[19:15]) | RowBits'(b_offset);
    wire [RowBits-1:0] rd_vd_row = RowBits'(insn[11:7]) | RowBits'(read_offset);
    wire [2:0] wr_offset = row_mul_op ? mul_wb_offset
        : d_mask_result || row_reduce_op ? '0 : row_offset;
    wire [RowBits-1:0] wr_vd_row = RowBits'(insn[11:7]) | RowBits'(wr_offset);
    always_comb begin
      if (in_decode)
        simd_rd_row = scan_read_v0 ? '0
            : read_b_first ? RowBits'(insn[19:15])
            : (d_vs2 || d_mask_scan) ? RowBits'(insn[24:20])
            : RowBits'(insn[19:15]);
      else if (in_row_mask_req) simd_rd_row = '0;
      else if (in_row_mask_rsp) simd_rd_row = RowBits'(insn[24:20]);
      else if (in_row_cmp_old_req) simd_rd_row = RowBits'(insn[11:7]);
      else if (gather_first_read && gather_need_hi) simd_rd_row = b_row | RowBits'(1);
      else if (gather_first_read || in_row_gather_hi) simd_rd_row = RowBits'(insn[24:20]);
      else if (in_row_a_req || in_row_reduce || in_row_slide_next) simd_rd_row = a_row;
      else if (in_row_b_req || gather_next_idx) simd_rd_row = b_row;
      else if (in_row_gather_exec)
        simd_rd_row = RowBits'(insn[24:20]) | RowBits'(gather_src_q + 3'd1);
      else if (in_row_write) simd_rd_row = d_vs2 ? a_row : b_row;
      else if (in_row_resize) simd_rd_row = d_src_vector ? b_row : a_row;
      else simd_rd_row = prefetch_a ? a_row : prefetch_b ? b_row : rd_vd_row;
    end
    wire row_vrf_read = in_row_mask_req || in_row_cmp_old_req
        || (in_row_a_req && (!row_gather_vv_op || (&bank_rsp_valid)))
        || row_decode_read || (in_row_mask_rsp && d_mask_scan && (&bank_rsp_valid))
        || (in_row_b_req && row_b_ready)
        || (in_row_old_req && (&bank_rsp_valid))
        || (in_row_reduce && (&bank_rsp_valid) && row_more)
        || (in_row_slide_next && (&bank_rsp_valid))
        || (in_row_gather_hi && (&bank_rsp_valid))
        || (in_row_gather_exec && (&bank_rsp_valid) && (gather_more_src || row_more))
        || (in_row_gather_wb && row_more && (&bank_rsp_valid) && (&bank_wr_ready))
        || row_write_prefetch || resize_prefetch
        || (mul_prefetch && mul_operand_valid && !mul_stall);
    assign row_vrf_rd_valid = row_vrf_read ? 2'b11 : 2'b00;
    assign row_vrf_wr_valid = row_vrf_write ? {|row_vrf_be[1], |row_vrf_be[0]} : 2'b00;
    assign row_vrf_rsp_ready = (in_row_mask_rsp || (in_row_b_req && d_vs2)
        || (in_row_a_req && (cmp_read_old || row_resize_op || row_reduce_op || row_gather_vv_op))
        || in_row_scan_rsp || in_row_old_req || in_row_write
        || ((in_row_mul_lo || in_row_mul_hi || in_row_mul_old) && !mul_stall)
        || in_row_resize || in_row_reduce || in_row_slide_next
        || in_row_gather_hi || in_row_gather_exec
        || (in_row_gather_wb && row_more && (&bank_wr_ready))) ? 2'b11 : 2'b00;
    assign row_vrf_rd_row = {2{simd_rd_row}};
    assign row_vrf_wr_row = {2{wr_vd_row}};
    // Fold registered gather_result_q into the fast one-shot mux branch so
    // the late packed ALU writeback path to u_vrf gains zero mux levels.
    wire [127:0] fast_row_wdata = in_row_gather_wb ? gather_result_q : one_shot_wdata;
    assign row_vrf_wdata = row_mul_write ? {md_simd_result, mul_res_lo_q}
        : in_row_resize && d_narrow
        ? {narrow_result, narrow_hi_q ? mul_res_lo_q : narrow_result}
        : row_slide_op ? slide_data
        : (row_one_shot || in_row_gather_wb) ? fast_row_wdata
        : d_mask_result ? {8{cmp_pair}} : {packed_result_hi, packed_result};
    // The gather writes only active body bytes. Retaining inactive and
    // tail elements is permitted for both settings of vma and vta.
    wire [15:0] data_be = {packed_byte_enable_hi, packed_byte_enable}
        & (row_slide_op ? slide_enable : 16'hffff);
    assign row_vrf_be = row_reduce_op ? {8'd0, seed_be}
        : row_one_shot ? one_shot_be
        : d_mask_result ? cmp_be : data_be;
  end else begin : g_no_row_vrf_mux
    assign upper_source_half = 1'b0;
    assign row_scan_value = '0;
    assign row_scan_missing = 1'b0;
    assign row_vrf_rd_valid = '0;
    assign row_vrf_wr_valid = '0;
    assign row_vrf_rsp_ready = '0;
    assign row_vrf_rd_row = '0;
    assign row_vrf_wr_row = '0;
    assign row_vrf_wdata = '0;
    assign row_vrf_be = '0;
  end

  // Between commands validity tracks the architectural register. During a masked
  // operation the data is its predicate snapshot: a compare can overwrite v0
  // only a byte pair at a time, and such writes leave the snapshot intact.
  if (RowSimd) begin : g_v0_cache
    logic [1:0] write_v0;
    for (genvar b = 0; b < 2; b++) begin : g_bank
      assign write_v0[b] = vrf_wr_valid[b] && vrf_wr_row[b] == '0;
    end
    wire full_write = CachePredicate && (&write_v0) && (&vrf_wr_be);
    wire read_mask = in_row_mask_rsp && (&bank_rsp_valid);
    always_ff @(posedge clock) begin
      if (reset || kill_valid || !CachePredicate) v0_cache_valid_q <= 1'b0;
      else if (|write_v0) v0_cache_valid_q <= full_write;
      else if (read_mask) v0_cache_valid_q <= 1'b1;
      if (full_write) v0_row_cache_q <= vrf_wr_wdata;
      else if (read_mask) v0_row_cache_q <= bank_rdata;
    end
  end else begin : g_no_v0_cache
    assign v0_cache_valid_q = 1'b0;
    assign v0_row_cache_q = '0;
  end

  wire resize_b_hi_sel = d_narrow ? narrow_hi_q : upper_source_half;
  assign row_ctrl_flags = {word_simd_op, row_simd_op, row_mul_op, row_resize_op, row_reduce_op,
      row_gather_op, slide_pair, read_b_first, row_b_ready, cmp_read_old, gather_in_range,
      row_single_source, three_reads, row_more, need_high, resize_b_hi_sel, mul_step,
      row_scan_decode, scan_illegal, scan_read_v0, row_first_read, row_decode_zero, row_fill_done,
      row_write_done, row_mul_write_done, resize_fire, resize_done, fold_done, seed_once, row_sat,
      v0_cache_valid_q, packed_old, row_scan_missing, row_gather_vv_op, gather_need_hi,
      gather_more_src, row_gather_wb_done};
  assign row_data_out = {packed_count, packed_mask_data, packed_result, packed_result_hi,
      packed_byte_enable, packed_byte_enable_hi, seed_be, seed_word, next_word, next_row_index,
      mul_src_lo, mul_src_hi, row_scan_value};
  assign md_simd_req = {md_simd_valid, md_simd_a, md_simd_b, md_simd_addend};
  assign row_vrf_out = {row_vrf_access, row_vrf_rd_valid, row_vrf_rd_row, row_vrf_rsp_ready,
      row_vrf_wr_valid, row_vrf_wr_row, row_vrf_wdata, row_vrf_be};

`ifdef RAPT_SVA_ACTIVE
  logic gather_read_q;
  wire gather_read = row_gather_op && gather_a_fire;
  always_ff @(posedge clock) begin
    if (reset || in_decode) gather_read_q <= 1'b0;
    else if (gather_read) gather_read_q <= 1'b1;
  end
  `RAPT_SVA_IMPLY(clock, reset, VPU_GATHER_ONE_READ, gather_read, gather_in_range && !gather_read_q)
  `RAPT_SVA_IMPLY(clock, reset, VPU_GATHER_SNAPSHOT, row_gather_op && in_row_fill,
                  gather_read_q == gather_in_range)
  `RAPT_SVA_IMPLY(clock, reset, VPU_MUL_PREFETCH_FIRE, mul_prefetch && mul_step,
                  (&row_vrf_rd_valid) && (&bank_rd_ready))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MUL_STALL, mul_stall,
                  !md_simd_valid && !(|row_vrf_rd_valid) && !(|row_vrf_rsp_ready))
`endif
endmodule
