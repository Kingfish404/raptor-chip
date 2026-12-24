`include "rapt.svh"

// Floating-point vector execution cluster: FP decode, FMA/arith, div/sqrt,
// misc/estimate, format conversion, int<->fp converters, FP transfer,
// FP reduction engine, 128-bit FP row streamer, and pipelined FP writeback FIFO.
module rapt_vpu_fp_cluster #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit Wide = (`RAPT_VPU_FP_WIDE != 0),
    parameter bit ShareIntFpConverters = 1,
    parameter bit Zvfhmin = 0,
    parameter int AddrBits = $clog2(32 * VLEN / 8),
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
) (
    input logic clock,
    input logic reset,
    input logic commit_enable,
    input logic [99:0] fp_cmd_in,
    input logic [2*XLEN+$clog2(VLEN)+IndexBits+4:0] fp_csr_in,
    input logic [IndexBits+5:0] fp_meta_in,
    input logic [127:0] op_a,
    input logic [127:0] op_b,
    input logic [127:0] op_old,
    input logic [8:0] fp_state_oh,
    input logic [65:0] fp_elem_fb,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [3*Banks+127:0] fp_bank_fb,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [14:0] fp_dec_flags,
    output logic [71:0] ft_out,
    output logic [139:0] fp_exec_rsp,
    output logic [2:0] fp_wb_count_q,
    output logic [8:0] fr_status,
    output logic [AddrBits+3*IndexBits+68:0] fp_elem_links,
    output logic [10:0] fp_stream_out,
    output logic [383:0] fp_row_ops,
    output logic [2*RowBits+Banks*BankBits+Banks*(BankBits/8)+1:0] fp_row_vrf
);
  localparam bit RowPort128 = Banks == 2 && BankBits == 64 && VLEN >= 128;

  localparam bit WideRows = RowPort128 && Wide && ELEN >= 64;
  localparam bit RowTree = WideRows && VLEN == 128;
  logic [31:0] insn;
  logic [63:0] frs1;
  logic [2:0] frm;
  logic fp_enabled;
  assign {insn, frs1, frm, fp_enabled} = fp_cmd_in;

  logic enabled_q;
  logic [2:0] vtype_sew;
  logic vtype_vill;
  logic [XLEN-1:0] sub_vtype, vl;
  logic [$clog2(VLEN)-1:0] vstart;
  logic [IndexBits-1:0] element_vlmax;
  assign {enabled_q, vtype_sew, vtype_vill, sub_vtype, vl, vstart, element_vlmax} = fp_csr_in;

  logic [1:0] sew_q, d_size_q;
  logic [IndexBits-1:0] index_q;
  logic mask_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic bad_group;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {sew_q, d_size_q, index_q, mask_q, bad_group} = fp_meta_in;

  wire [63:0] row_a_hi_q = op_a[127:64];
  wire [63:0] a_q = op_a[63:0];
  wire [63:0] row_b_hi_q = op_b[127:64];
  wire [63:0] b_q = op_b[63:0];
  wire [63:0] row_old_hi_q = op_old[127:64];
  wire [63:0] old_q = op_old[63:0];

  /* verilator lint_off UNUSEDSIGNAL */
  wire in_decode, in_fp_start, in_fp_run, in_next_elem;
  wire in_fp_stream, in_fr_start, in_fr_run, in_ft_rsp, in_idle_accept;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {in_idle_accept, in_ft_rsp, in_fr_run, in_fr_start, in_fp_stream, in_next_elem, in_fp_run,
          in_fp_start, in_decode} = fp_state_oh;

  logic elem_ready, elem_rsp_valid;
  logic [63:0] elem_rdata;
  assign {elem_ready, elem_rsp_valid, elem_rdata} = fp_elem_fb;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [Banks-1:0] bank_rd_ready, bank_wr_ready, bank_rsp_valid;
  logic [63:0] bank_lo64, bank_hi64;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {bank_rd_ready, bank_wr_ready, bank_rsp_valid, bank_lo64, bank_hi64} = fp_bank_fb;

  logic fp_recognized, fp_legal, fp_scalar, fp_old, fp_neg_product, fp_neg_addend;
  logic ft_recognized, ft_legal, ft_scalar, ft_write_vector, ft_write_scalar, ft_read_source;
  logic [2:0] ft_operation;
  logic [IndexBits-1:0] ft_source_index, ft_destination_index;
  logic [63:0] ft_result;
  logic raw_fp_recognized, raw_fp_legal;
  logic if_recognized, if_legal, if_to_float, if_unsigned, if_widen, if_narrow, if_double;
  logic [1:0] if_integer_size;
  logic [2:0] if_rm, if_select;
  logic [4:0] if_ready, if_valid, if_illegal;
  logic [4:0][63:0] if_result;
  logic [4:0][4:0] if_flags;
  logic fr_recognized, fr_legal, fr_active, fr_ready, fr_done, fr_trap;
  logic fr_vr_valid, fr_vr_write, fr_vr_rsp_ready;
  logic [AddrBits-1:0] fr_vr_addr;
  logic [1:0] fr_vr_size, fr_op;
  logic [63:0] fr_vr_wdata, fr_a, fr_b, fr_result;
  logic [4:0] fr_flags, fr_service_flags;
  logic fr_req_valid, fr_req_ready, fr_rsp_valid, fr_rsp_ready, fr_double, fr_illegal;
  logic [2:0] fr_rm;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0] tree_op;
  logic tree_double, unused_fr_widen, unused_fr_ordered;
  /* verilator lint_on UNUSEDSIGNAL */
  logic tree_start, tree_active, tree_done, tree_req;
  logic [4:0] tree_flags;
  logic [127:0] tree_a, tree_b, tree_wdata;
  logic [3:0] tree_lanes;
  logic tree_rd, tree_wr;
  logic [4:0] tree_rd_addr, tree_wr_addr;
  logic [15:0] tree_be;
  logic [127:0] row_arith_result;
  logic [3:0] row_arith_lanes;
  logic fp_convert, fp_narrow;
  // Only the ELEN64 conversion instance consumes this decoder control.
  /* verilator lint_off UNUSEDSIGNAL */
  logic fp_odd;
  /* verilator lint_on UNUSEDSIGNAL */
  logic convert_ready, convert_valid, convert_illegal;
  logic [63:0] convert_result;
  logic [4:0] convert_flags;
  logic fp_widen, fp_wide_a;
  logic [63:0] fp_expanded_a, fp_expanded_b, fp_exec_a, fp_exec_b;
  logic fp_misc, fp_mask_result;
  logic [3:0] fp_misc_operation;
  logic [1:0][63:0] fp_misc_result;
  logic [1:0][4:0] fp_misc_flags;
  logic [1:0] fp_misc_illegal;
  logic fp_divsqrt, fp_sqrt, fp_uses_vs1;
  logic div_ready, div_valid, div_illegal, selected_fp_ready, selected_fp_valid;
  logic selected_fp_illegal;
  logic [63:0] div_result, selected_fp_result;
  logic [4:0] div_flags, selected_fp_flags;
  logic [1:0] fp_operation;
  logic [63:0] fp_a, fp_b, fp_c;
  logic [1:0] fp_ready, fp_valid, fp_illegal;
  logic [1:0][63:0] fp_result;
  logic [1:0][4:0] fp_flags;
  logic fp_arith_elem, fp_pipe_op;
  logic fp_stream_active, fp_stream_start, fp_stream_done;
  logic fp_stream_valid, fp_stream_ready, fp_stream_load;
  logic fp_stream_fma_op, fp_stream_row_op, fp_stream_est_op, fp_stream_cvt_op;
  logic fp_row_exec_valid;
  logic [3:0] fp_row_lane_active;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0] fp_misc_row_cmp;
  logic [127:0] fp_misc_row_result;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [4:0] fp_misc_row_flags;
  logic fp_misc_row_illegal;
  logic fp_row_rd_valid, fp_row_wr_valid;
  logic [RowBits-1:0] fp_row_rd_addr, fp_row_wr_addr;
  logic [127:0] fp_row_vs2, fp_row_vs1, fp_row_vd;
  logic [Banks-1:0][BankBits-1:0] fp_row_wdata;
  logic [Banks-1:0][BankBits/8-1:0] fp_row_be;
  logic [2:0] fp_issue_half;
  logic est_req_ready, est_valid_q, est_illegal_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] est_res_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] est_comb_result;
  logic [4:0] est_flags_q, est_comb_flags;
  logic est_comb_illegal;
  logic stream_flag_ready, stream_flag_valid;
  logic [4:0] stream_flag_bits;
  logic [3:0][IndexBits-1:0] fp_wb_idx_q;
  logic [IndexBits-1:0] fp_wb_addr_idx_q;
  logic [1:0] fp_wb_head_q, fp_wb_tail_q;

  rapt_vpu_fp_widen u_fp_expand_a (
      .value(fp_a[31:0]),
      .result(fp_expanded_a)
  );
  rapt_vpu_fp_widen u_fp_expand_b (
      .value(fp_b[31:0]),
      .result(fp_expanded_b)
  );
  assign fr_active = in_fr_start || in_fr_run;
  rapt_vpu_fp_reduce_decode #(
      .ELEN(ELEN)
  ) u_fr_decode (
      .insn(insn),
      .sew(vtype_sew),
      .frm(frm),
      .enabled(enabled_q && fp_enabled),
      .vill(vtype_vill),
      .recognized(fr_recognized),
      .legal(fr_legal),
      .operation(tree_op),
      .source_double(tree_double),
      .widen(unused_fr_widen),
      .ordered_sum(unused_fr_ordered)
  );
  rapt_vpu_fp_reduce_engine #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .RowTree(RowTree)
  ) u_fr_engine (
      .clock(clock),
      .reset(reset),
      .cmd_valid(in_fr_start),
      .cmd_ready(fr_ready),
      .cmd_insn(insn),
      .cmd_vtype(sub_vtype),
      .cmd_vl(vl),
      .cmd_vstart(vstart),
      .cmd_frm(frm),
      .cmd_enabled(enabled_q && fp_enabled),
      .done_valid(fr_done),
      .done_ready(in_fr_run),
      .done_trap(fr_trap),
      .done_flags(fr_flags),
      .tree_start(tree_start),
      .tree_active(tree_active),
      .tree_done(tree_done),
      .tree_flags(tree_flags),
      .vr_valid(fr_vr_valid),
      .vr_ready(elem_ready && fr_active),
      .vr_write(fr_vr_write),
      .vr_addr(fr_vr_addr),
      .vr_size(fr_vr_size),
      .vr_wdata(fr_vr_wdata),
      .vr_rsp_valid(elem_rsp_valid && fr_active),
      .vr_rsp_ready(fr_vr_rsp_ready),
      .vr_rdata(elem_rdata),
      .service_req_valid(fr_req_valid),
      .service_req_ready(fr_req_ready),
      .service_op(fr_op),
      .service_double(fr_double),
      .service_rm(fr_rm),
      .service_a(fr_a),
      .service_b(fr_b),
      .service_rsp_valid(fr_rsp_valid),
      .service_rsp_ready(fr_rsp_ready),
      .service_result(fr_result),
      .service_flags(fr_service_flags),
      .service_illegal(fr_illegal)
  );
  wire tree_sum = tree_active && tree_op == 0;
  wire tree_misc = tree_active && tree_op != 0;
  if (RowTree) begin : g_tree
    logic tree_valid;
    logic [4:0] tree_exceptions;
    logic [127:0] tree_result;
    logic misc_valid_q;
    logic [127:0] misc_result_q;
    logic [4:0] misc_flags_q;
    always_ff @(posedge clock) begin
      if (reset) misc_valid_q <= 1'b0;
      else misc_valid_q <= tree_misc && tree_req;
      if (tree_misc && tree_req) begin
        misc_result_q <= fp_misc_row_result;
        misc_flags_q <= fp_misc_row_flags;
      end
    end
    assign tree_valid = tree_sum ? fp_valid[tree_double] : misc_valid_q;
    assign tree_result = tree_sum ? row_arith_result : misc_result_q;
    assign tree_exceptions = tree_sum ? fp_flags[tree_double] : misc_flags_q;
    rapt_vpu_fp_tree u_tree (
        .clock(clock),
        .reset(reset),
        .start(tree_start),
        .vs2(insn[24:20]),
        .vs1(insn[19:15]),
        .vd(insn[11:7]),
        .masked(!insn[25]),
        .dbl(tree_double),
        .operation(tree_op),
        .rm(frm),
        .vl(vl[5:0]),
        .done(tree_done),
        .flags(tree_flags),
        .rd_valid(tree_rd),
        .rd_ready(&bank_rd_ready),
        .rd_addr(tree_rd_addr),
        .rd_rsp_valid(&bank_rsp_valid),
        .rdata({bank_hi64, bank_lo64}),
        .wr_valid(tree_wr),
        .wr_ready(&bank_wr_ready),
        .wr_addr(tree_wr_addr),
        .wdata(tree_wdata),
        .be(tree_be),
        .req_valid(tree_req),
        .a(tree_a),
        .b(tree_b),
        .lanes(tree_lanes),
        .rsp_valid(tree_valid),
        .result(tree_result),
        .exceptions(tree_exceptions)
    );
    `RAPT_SVA_IMPLY(clock, reset, VPU_TREE_CREDIT, tree_sum && tree_req, fp_ready[tree_double])
  end else begin : g_no_tree
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_tree = tree_start || tree_req || tree_sum;
    /* verilator lint_on UNUSEDSIGNAL */
    assign {tree_done, tree_flags, tree_req, tree_rd, tree_wr} = '0;
    assign {tree_rd_addr, tree_wr_addr, tree_wdata, tree_be} = '0;
    assign {tree_a, tree_b, tree_lanes} = '0;
  end

  // An element sum reduction has one outstanding request and is in RUN by the time the FMA
  // responds. Its same-cycle request/response handshake is needed only for min/max.
  assign fr_req_ready = fr_op == 0 ? fp_ready[fr_double] : 1'b1;
  assign fr_rsp_valid = fr_active && !tree_active && (fr_op == 0 ? fp_valid[fr_double]
      : fr_req_valid);
  assign fr_result = fr_op == 0 ? fp_result[fr_double] : fp_misc_result[fr_double];
  assign fr_service_flags = fr_op == 0 ? fp_flags[fr_double] : fp_misc_flags[fr_double];
  assign fr_illegal = fr_op == 0 ? fp_illegal[fr_double] : fp_misc_illegal[fr_double];
  assign fp_exec_a = fp_widen && !fp_wide_a ? fp_expanded_a : fp_a;
  assign fp_exec_b = fp_widen ? fp_expanded_b : fp_b;

  // The row streamer shares the integer row operand registers. Selecting halfword zero
  // supplies the original scalar operand for every operation on the element path.
  function automatic logic [63:0] fp_operand(input logic [63:0] lo, input logic [63:0] hi);
    logic [63:0] half;
    logic [31:0] word;
    half = fp_issue_half[2] ? hi : lo;
    word = fp_issue_half[1] ? half[63:32] : half[31:0];
    return {half[63:32], word[31:16], fp_issue_half[0] ? word[31:16] : word[15:0]};
  endfunction

  rapt_vpu_fp_decode #(
      .ELEN(ELEN),
      .Zvfhmin(Zvfhmin)
  ) u_fp_decode (
      .insn(insn),
      .sew(vtype_sew),
      .frm(frm),
      .enabled(enabled_q && fp_enabled),
      .vill(vtype_vill),
      .vs2(fp_operand(a_q, row_a_hi_q)),
      .vs1(fp_operand(b_q, row_b_hi_q)),
      .old_destination(fp_operand(old_q, row_old_hi_q)),
      .scalar(frs1),
      .recognized(raw_fp_recognized),
      .legal(raw_fp_legal),
      .source_scalar(fp_scalar),
      .format_convert(fp_convert),
      .narrow(fp_narrow),
      .round_odd(fp_odd),
      .widen(fp_widen),
      .wide_source_a(fp_wide_a),
      .miscellaneous(fp_misc),
      .mask_result(fp_mask_result),
      .misc_operation(fp_misc_operation),
      .divide_sqrt(fp_divsqrt),
      .sqrt_operation(fp_sqrt),
      .uses_vs1(fp_uses_vs1),
      .uses_old_destination(fp_old),
      .operation(fp_operation),
      .negate_product(fp_neg_product),
      .negate_addend(fp_neg_addend),
      .a(fp_a),
      .b(fp_b),
      .c(fp_c)
  );
  assign fp_recognized = raw_fp_recognized || if_recognized || ft_recognized || fr_recognized;
  assign fp_legal = raw_fp_legal || if_legal || ft_legal || fr_legal;
  assign ft_scalar = ft_recognized && (ft_operation == 2 || ft_operation == 3);
  rapt_vpu_fp_transfer #(
      .ELEN(ELEN),
      .VLEN(VLEN)
  ) u_fp_transfer (
      .insn(insn),
      .sew(vtype_sew),
      .frm(frm),
      .enabled(enabled_q && fp_enabled),
      .vill(vtype_vill),
      .mask_bit(mask_q),
      .scalar(frs1),
      .vector_element(in_ft_rsp ? elem_rdata : a_q),
      .index(index_q),
      .vl(IndexBits'(vl)),
      .vlmax(element_vlmax),
      .vstart(IndexBits'(vstart)),
      .recognized(ft_recognized),
      .legal(ft_legal),
      .operation(ft_operation),
      .write_vector(ft_write_vector),
      .write_scalar(ft_write_scalar),
      .read_source(ft_read_source),
      .source_index(ft_source_index),
      .destination_index(ft_destination_index),
      .result(ft_result)
  );
  rapt_vpu_int_fp_decode #(
      .ELEN(ELEN)
  ) u_int_fp_decode (
      .insn(insn),
      .sew(vtype_sew),
      .frm(frm),
      .enabled(enabled_q && fp_enabled),
      .vill(vtype_vill),
      .recognized(if_recognized),
      .legal(if_legal),
      .to_float(if_to_float),
      .unsigned_integer(if_unsigned),
      .widen(if_widen),
      .narrow(if_narrow),
      .float_double(if_double),
      .integer_size(if_integer_size),
      .rounding_mode(if_rm)
  );
  // Five ISA width pairs: FP32/I16, FP32/I32, FP32/I64, FP64/I32, FP64/I64.
  assign if_select = if_double ? (if_integer_size == 3 ? 3'd4 : 3'd3)
      : if_integer_size == 3 ? 3'd2 : if_integer_size == 2 ? 3'd1 : 3'd0;
  if (ShareIntFpConverters) begin : gen_shared_int_fp
    logic [1:0] ready, valid, illegal;
    logic [1:0][63:0] value;
    logic [1:0][4:0] flags;
    logic conv_ready, conv_valid, conv_illegal;
    logic [63:0] conv_value;
    logic [4:0] conv_flags;
    rapt_vpu_fp_int_pipe #(
        .MultiFormat(ELEN >= 64)
    ) u_convert (
        .clock(clock),
        .reset(reset),
        .req_valid((in_fp_start || fp_stream_valid) && if_recognized
            && (ELEN >= 64 || !if_double)),
        .req_ready(conv_ready),
        .float_double(ELEN >= 64 ? if_double : 1'b0),
        .to_float(if_to_float),
        .unsigned_integer(if_unsigned),
        .integer_size(if_integer_size),
        .operand(fp_operand(a_q, row_a_hi_q)),
        .rm((if_to_float && if_widen) ? 3'd0 : if_rm),
        .rsp_valid(conv_valid),
        .rsp_ready((in_fp_run || fp_stream_ready) && if_recognized
            && (ELEN >= 64 || !if_double)),
        .result(conv_value),
        .flags(conv_flags),
        .illegal(conv_illegal)
    );
    if (ELEN >= 64) begin : gen_multi
      assign ready = {2{conv_ready}};
      assign valid = {conv_valid && if_double, conv_valid && !if_double};
      assign value = {2{conv_value}};
      assign flags = {2{conv_flags}};
      assign illegal = {2{conv_illegal}};
    end else begin : gen_single
      assign ready = {1'b0, conv_ready};
      assign valid = {1'b0, conv_valid};
      assign value = {64'd0, conv_value};
      assign flags = {5'd0, conv_flags};
      assign illegal = {1'b0, conv_illegal};
    end
    for (genvar pair_index = 0; pair_index < 5; pair_index++) begin : gen_pair
      localparam int Precision = pair_index >= 3 ? 1 : 0;
      assign if_ready[pair_index] = ready[Precision];
      assign if_valid[pair_index] = valid[Precision];
      assign if_result[pair_index] = value[Precision];
      assign if_flags[pair_index] = flags[Precision];
      assign if_illegal[pair_index] = illegal[Precision];
    end
  end else begin : gen_fixed_int_fp
    for (genvar pair_index = 0; pair_index < 5; pair_index++) begin : gen_pair
      if (pair_index < 2 || ELEN >= 64) begin : gen_supported
        localparam int IntegerBits = pair_index == 0 ? 16
            : (pair_index == 1 || pair_index == 3) ? 32 : 64;
        rapt_vpu_int_fp #(
            .FloatDouble(pair_index >= 3),
            .IntBits(IntegerBits)
        ) u_convert (
            .clock(clock),
            .reset(reset),
            .req_valid((in_fp_start || fp_stream_valid) && if_recognized
                && if_select == 3'(pair_index)),
            .req_ready(if_ready[pair_index]),
            .to_float(if_to_float),
            .unsigned_integer(if_unsigned),
            .operand(fp_operand(a_q, row_a_hi_q)),
            .rm((if_to_float && if_widen) ? 3'd0 : if_rm),
            .rsp_valid(if_valid[pair_index]),
            .rsp_ready((in_fp_run || fp_stream_ready) && if_recognized
                && if_select == 3'(pair_index)),
            .result(if_result[pair_index]),
            .flags(if_flags[pair_index]),
            .illegal(if_illegal[pair_index])
        );
      end else begin : gen_absent
        assign if_ready[pair_index] = 0;
        assign if_valid[pair_index] = 0;
        assign if_result[pair_index] = 0;
        assign if_flags[pair_index] = 0;
        assign if_illegal[pair_index] = 0;
      end
    end
  end

  wire fp_estimate_op = fp_misc && (fp_misc_operation == 4'd12 || fp_misc_operation == 4'd13);
  assign fp_stream_fma_op = raw_fp_legal && !fp_misc && !fp_divsqrt && !fp_convert
      && !fp_widen && !fp_narrow;
  assign fp_stream_row_op = raw_fp_legal && fp_misc && !fp_estimate_op;
  assign fp_stream_est_op = raw_fp_legal && fp_estimate_op;
  assign fp_stream_cvt_op = (raw_fp_legal && fp_convert) || if_legal;

  wire [63:0] fp_scalar_boxed = (sew_q == 2'd2 && frs1[63:32] != 32'hffff_ffff)
      ? 64'h0000_0000_7fc0_0000 : frs1;
  wire [127:0] fp_row_b_mux = fp_scalar
      ? (sew_q[0] ? {fp_scalar_boxed, fp_scalar_boxed} : {4{fp_scalar_boxed[31:0]}})
      : op_b;
  wire piped_row = WideRows && fp_stream_fma_op;
  wire misc_row_mode = fp_stream_active && fp_stream_row_op;
  logic [63:0] misc_lane0_result;
  logic [4:0] misc_lane0_flags;
  logic misc_lane0_illegal;
  rapt_vpu_fp_misc_row #(
      .SupportDouble(ELEN >= 64)
  ) u_misc_row (
      .double_precision(tree_misc ? tree_double : misc_row_mode ? sew_q[0] : (fr_active
          ? fr_double : sew_q[0])),
      .a(tree_misc ? tree_a : misc_row_mode ? op_a : {64'd0, fr_active ? fr_a : fp_a}),
      .b(tree_misc ? tree_b : misc_row_mode ? fp_row_b_mux : {64'd0, fr_active ? fr_b : fp_b}),
      .operation(tree_misc ? (tree_op == 2'd2 ? 4'd1 : 4'd0) : misc_row_mode ? fp_misc_operation
          : fr_active ? (fr_op == 2'd2 ? 4'd1 : 4'd0) : fp_misc_operation),
      .lane_active(tree_misc ? tree_lanes : misc_row_mode ? fp_row_lane_active : 4'b0001),
      .result(fp_misc_row_result),
      .cmp_bits(fp_misc_row_cmp),
      .flags(fp_misc_row_flags),
      .illegal(fp_misc_row_illegal),
      .lane0_result(misc_lane0_result),
      .lane0_flags(misc_lane0_flags),
      .lane0_illegal(misc_lane0_illegal)
  );

  if (ELEN >= 64) begin : gen_fp_multi
    logic [63:0] arith_result;
    logic [4:0] arith_flags;
    logic estimate_selected;
    logic arith_double, arith_elem, arith_ready, arith_valid, arith_illegal;
    assign estimate_selected = !fr_active
        && (fp_misc_operation == 4'd12 || fp_misc_operation == 4'd13);
    rapt_vpu_fp_estimate_multi u_estimate (
        .double_precision(sew_q[0]),
        .operand(fp_a),
        .reciprocal_sqrt(fp_misc_operation == 4'd13),
        .rm(fp_misc_operation == 4'd13 ? 3'd0 : frm),
        .result(est_comb_result),
        .flags(est_comb_flags),
        .illegal(est_comb_illegal)
    );
    assign fp_misc_result = {2{estimate_selected ? est_comb_result : misc_lane0_result}};
    assign fp_misc_flags = {2{estimate_selected ? est_comb_flags : misc_lane0_flags}};
    assign fp_misc_illegal = {2{estimate_selected ? est_comb_illegal : misc_lane0_illegal}};
    assign arith_double = tree_sum ? tree_double : fr_active ? fr_double : d_size_q[0];
    assign arith_elem = !if_recognized && !fp_divsqrt && !fp_misc && !fp_convert && d_size_q[1];
    wire request = (fr_active && fr_req_valid && fr_op == 2'd0)
        || (in_fp_start && arith_elem) || (fp_stream_valid && fp_stream_fma_op);
    wire consume = (fr_active && fr_op == 2'd0) || (in_fp_run && arith_elem)
        || (in_next_elem && fp_pipe_op && selected_fp_valid)
        || (fp_stream_ready && fp_stream_fma_op);
    if (WideRows) begin : g_wide
      wire use_row = fp_stream_active && fp_stream_fma_op;
      // The same operand permutation as the element decoder. In vfmadd
      // the old destination is a factor, in vfmacc it is the addend.
      wire swap_ab = fp_old || insn[31:26] == 6'h27;
      wire [127:0] row_a = swap_ab ? fp_row_b_mux : op_a;
      wire [127:0] row_b = fp_old && !insn[28] ? op_old : swap_ab ? op_a : fp_row_b_mux;
      wire [127:0] row_c = insn[28] ? op_old : op_a;
      wire [63:0] elem_a = fr_active ? fr_a : fp_exec_a;
      wire [63:0] elem_b = fr_active ? fr_b : fp_exec_b;
      // Scalar requests enable lane zero only. Keep the upper half on the
      // row datapath to avoid a second 64-bit mux per operand.
      wire [127:0] arith_a = {row_a[127:64], use_row ? row_a[63:0] : elem_a};
      wire [127:0] arith_b = {row_b[127:64], use_row ? row_b[63:0] : elem_b};
      wire [127:0] arith_c = {row_c[127:64], use_row ? row_c[63:0] : fp_c};
      rapt_vpu_fp_row_arith u_arith (
          .clock(clock),
          .reset(reset),
          .req_valid(tree_sum ? tree_req : request),
          .req_ready(arith_ready),
          .req_double(arith_double),
          .lanes(tree_sum ? tree_lanes : use_row ? fp_row_lane_active : 4'b0001),
          .operation(fr_active ? 2'd1 : fp_operation),
          .a(tree_sum ? tree_a : arith_a),
          .b(tree_sum ? tree_b : arith_b),
          .c(arith_c),
          .negate_product(!fr_active && fp_neg_product),
          .negate_addend(!fr_active && fp_neg_addend),
          .rm(fr_active && !tree_sum ? fr_rm : frm),
          .rsp_valid(arith_valid),
          .rsp_ready(tree_sum || consume),
          .result(row_arith_result),
          .rsp_lanes(row_arith_lanes),
          .flags(arith_flags),
          .illegal(arith_illegal)
      );
      assign arith_result = arith_double ? row_arith_result[63:0] : {32'd0, row_arith_result[31:0]};
    end else begin : g_compact
      assign row_arith_result = '0;
      assign row_arith_lanes = '0;
      rapt_vpu_fp_arith_multi #(
          .Pipelined(1'b1)
      ) u_arith (
          .clock(clock),
          .reset(reset),
          .req_valid(request),
          .req_ready(arith_ready),
          .req_double(arith_double),
          .operation(fr_active ? 2'd1 : fp_operation),
          .a(fr_active ? fr_a : fp_exec_a),
          .b(fr_active ? fr_b : fp_exec_b),
          .c(fr_active ? 64'd0 : fp_c),
          .negate_product(!fr_active && fp_neg_product),
          .negate_addend(!fr_active && fp_neg_addend),
          .rm(fr_active ? fr_rm : frm),
          .rsp_valid(arith_valid),
          .rsp_ready(consume),
          .result(arith_result),
          .flags(arith_flags),
          .illegal(arith_illegal)
      );
    end
    assign fp_ready = {2{arith_ready}};
    assign fp_valid = {arith_valid && arith_double, arith_valid && !arith_double};
    assign fp_result = {2{arith_result}};
    assign fp_flags = {2{arith_flags}};
    assign fp_illegal = {2{arith_illegal}};
  end else begin : gen_fp_single
    assign row_arith_result = '0;
    assign row_arith_lanes = '0;
    logic estimate_selected;
    assign estimate_selected = !fr_active
        && (fp_misc_operation == 4'd12 || fp_misc_operation == 4'd13);
    rapt_vpu_fp_estimate #(
        .Double(1'b0)
    ) u_estimate (
        .operand(fp_a),
        .reciprocal_sqrt(fp_misc_operation == 4'd13),
        .rm(fp_misc_operation == 4'd13 ? 3'd0 : frm),
        .result(est_comb_result),
        .flags(est_comb_flags),
        .illegal(est_comb_illegal)
    );
    assign fp_misc_result[0] = estimate_selected ? est_comb_result : misc_lane0_result;
    assign fp_misc_flags[0] = estimate_selected ? est_comb_flags : misc_lane0_flags;
    assign fp_misc_illegal[0] = estimate_selected ? est_comb_illegal : misc_lane0_illegal;
    assign fp_misc_result[1] = 64'd0;
    assign fp_misc_flags[1] = 5'd0;
    assign fp_misc_illegal[1] = 1'b0;
    rapt_vpu_fp_arith #(
        .Double(1'b0),
        .Pipelined(1'b1)
    ) u_arith (
        .clock(clock),
        .reset(reset),
        .req_valid((fr_active && fr_req_valid && fr_op == 2'd0 && !fr_double)
            || (in_fp_start && !if_recognized && !fp_divsqrt && !fp_misc
                && !fp_convert && d_size_q == 2'd2) || (fp_stream_valid && fp_stream_fma_op)),
        .req_ready(fp_ready[0]),
        .operation(fr_active ? 2'd1 : fp_operation),
        .a(fr_active ? fr_a : fp_exec_a),
        .b(fr_active ? fr_b : fp_exec_b),
        .c(fr_active ? 64'd0 : fp_c),
        .negate_product(!fr_active && fp_neg_product),
        .negate_addend(!fr_active && fp_neg_addend),
        .rm(fr_active ? fr_rm : frm),
        .rsp_valid(fp_valid[0]),
        .rsp_ready((fr_active && fr_op == 2'd0 && !fr_double)
            || (in_fp_run && !if_recognized && !fp_divsqrt && !fp_misc
                && !fp_convert && d_size_q == 2'd2)
            || (in_next_elem && fp_pipe_op && selected_fp_valid)
            || (fp_stream_ready && fp_stream_fma_op)),
        .result(fp_result[0]),
        .flags(fp_flags[0]),
        .illegal(fp_illegal[0])
    );
    assign fp_ready[1] = 1'b0;
    assign fp_valid[1] = 1'b0;
    assign fp_result[1] = 64'd0;
    assign fp_flags[1] = 5'd0;
    assign fp_illegal[1] = 1'b0;
  end

  // One-stage stallable pipeline register for single-lane streamed vfrec7/vfrsqrt7.
  assign est_req_ready = !reset && (!est_valid_q || (fp_stream_ready && fp_stream_est_op));
  always_ff @(posedge clock) begin
    if (reset || in_idle_accept) begin
      est_valid_q <= 1'b0;
      est_res_q <= 64'd0;
      est_flags_q <= 5'd0;
      est_illegal_q <= 1'b0;
    end else if (fp_stream_valid && fp_stream_est_op && est_req_ready) begin
      est_valid_q <= 1'b1;
      est_res_q <= est_comb_result;
      est_flags_q <= est_comb_flags;
      est_illegal_q <= est_comb_illegal;
    end else if (fp_stream_ready && fp_stream_est_op) begin
      est_valid_q <= 1'b0;
    end
  end

  rapt_vpu_divsqrt #(
      .ELEN(ELEN)
  ) u_fp_divsqrt (
      .clock(clock),
      .reset(reset),
      .req_valid(in_fp_start && fp_divsqrt),
      .req_ready(div_ready),
      .req_double(sew_q == 3),
      .req_sqrt(fp_sqrt),
      .a(fp_a),
      .b(fp_b),
      .rm(frm),
      .rsp_valid(div_valid),
      .rsp_ready(in_fp_run && fp_divsqrt),
      .result(div_result),
      .flags(div_flags),
      .illegal(div_illegal)
  );
  if (ELEN >= 64 || Zvfhmin) begin : gen_fp_convert
    rapt_vpu_fp_convert #(
        .Zvfhmin(Zvfhmin),
        .Pipelined(1'b1)
    ) u_convert (
        .clock(clock),
        .reset(reset),
        .req_valid((in_fp_start || fp_stream_valid) && fp_convert),
        .req_ready(convert_ready),
        .req_widen(fp_widen),
        .req_half(sew_q == 2'd1),
        .operand(fp_a),
        .rm(fp_odd ? 3'd6 : fp_widen ? 3'd0 : frm),
        .rsp_valid(convert_valid),
        .rsp_ready((in_fp_run || fp_stream_ready) && fp_convert),
        .result(convert_result),
        .flags(convert_flags),
        .illegal(convert_illegal)
    );
  end else begin : gen_no_fp_convert
    assign convert_ready = 0;
    assign convert_valid = 0;
    assign convert_illegal = 0;
    assign convert_result = 0;
    assign convert_flags = 0;
  end

  assign fp_arith_elem = !if_recognized && !fp_divsqrt && !fp_misc && !fp_convert
      && (ELEN >= 64 ? d_size_q[1] : d_size_q == 2'd2);
  assign fp_pipe_op = fp_recognized && fp_arith_elem && !fr_recognized && !ft_recognized;
  assign selected_fp_ready = if_recognized ? if_ready[if_select] : fp_convert
      ? convert_ready : fp_divsqrt ? div_ready : fp_ready[d_size_q[0]];
  assign selected_fp_valid = if_recognized ? if_valid[if_select] : fp_convert
      ? convert_valid : fp_divsqrt ? div_valid : fp_valid[d_size_q[0]];
  assign selected_fp_illegal = if_recognized ? if_illegal[if_select] : fp_convert
      ? convert_illegal : fp_divsqrt ? div_illegal : fp_illegal[d_size_q[0]];
  assign selected_fp_result = if_recognized ? if_result[if_select] : fp_convert
      ? convert_result : fp_divsqrt ? div_result : fp_result[d_size_q[0]];
  assign selected_fp_flags = if_recognized ? if_flags[if_select] : fp_convert
      ? convert_flags : fp_divsqrt ? div_flags : fp_flags[d_size_q[0]];

  assign fp_stream_active = RowPort128 && in_fp_stream;
  // Equal-width FMA, row-parallel simple FP/compares, streamed estimates, and
  // format/int-fp conversions share the 128-bit VRF streamer.
  assign fp_stream_start = RowPort128 && in_decode && !bad_group && XLEN'(vstart) < vl
      && (fp_stream_fma_op || fp_stream_row_op || fp_stream_est_op || fp_stream_cvt_op);

  wire stream_rsp_valid = fp_stream_est_op ? est_valid_q : selected_fp_valid;
  wire [4:0] stream_flags = fp_stream_est_op ? est_flags_q : selected_fp_flags;

  if (RowPort128) begin : g_fp_stream
    localparam int FpIndexBits = $clog2(VLEN / 4) + 1;
    wire [1:0] stream_src_size = (fp_narrow || if_narrow)
        ? (vtype_sew[1:0] + 2'd1) : vtype_sew[1:0];
    wire [1:0] stream_dst_size = (fp_widen || if_widen)
        ? (vtype_sew[1:0] + 2'd1) : vtype_sew[1:0];
    wire stream_req_ready = fp_stream_est_op ? est_req_ready : selected_fp_ready;
    wire [63:0] stream_result = fp_stream_est_op ? est_res_q : selected_fp_result;
    rapt_vpu_fp_stream #(
        .VLEN(VLEN)
    ) u_stream (
        .clock(clock),
        .reset(reset),
        .start(fp_stream_start),
        .active(fp_stream_active),
        .src_size(stream_src_size),
        .dst_size(stream_dst_size),
        .row_mode(fp_stream_row_op || piped_row),
        .piped_row(piped_row),
        .commit_enable(commit_enable),
        .rsp_lanes(row_arith_lanes),
        .rsp_row(row_arith_result),
        .mask_result(!if_recognized && fp_mask_result),
        .masked(!insn[25]),
        .vector_vs1(!if_recognized && fp_uses_vs1 && !fp_scalar),
        .uses_vd(!if_recognized && fp_old),
        .vs2(insn[24:20]),
        .vs1(insn[19:15]),
        .vd(insn[11:7]),
        .vstart(FpIndexBits'(vstart)),
        .vl(FpIndexBits'(vl)),
        .rd_valid(fp_row_rd_valid),
        .rd_ready(&bank_rd_ready),
        .rd_rsp_valid(&bank_rsp_valid),
        .rd_addr(fp_row_rd_addr),
        .rd_rdata({bank_hi64, bank_lo64}),
        .wr_valid(fp_row_wr_valid),
        .wr_ready(&bank_wr_ready),
        .wr_addr(fp_row_wr_addr),
        .wr_wdata(fp_row_wdata),
        .wr_be(fp_row_be),
        .load_operands(fp_stream_load),
        .vs2_data(fp_row_vs2),
        .vs1_data(fp_row_vs1),
        .vd_data(fp_row_vd),
        .issue_half(fp_issue_half),
        .req_valid(fp_stream_valid),
        .req_ready(stream_req_ready),
        .rsp_valid(stream_rsp_valid),
        .rsp_ready(fp_stream_ready),
        .result(stream_result),
        .row_exec_valid(fp_row_exec_valid),
        .row_lane_active(fp_row_lane_active),
        .row_result(fp_misc_row_result),
        .row_cmp_bits(fp_misc_row_cmp),
        .done(fp_stream_done)
    );
  end else begin : g_no_fp_stream
    assign fp_row_rd_valid = 1'b0;
    assign fp_row_wr_valid = 1'b0;
    assign fp_row_rd_addr = '0;
    assign fp_row_wr_addr = '0;
    assign fp_row_be = '0;
    assign fp_row_wdata = '0;
    assign fp_row_vs2 = '0;
    assign fp_row_vs1 = '0;
    assign fp_row_vd = '0;
    assign fp_issue_half = 3'd0;
    assign fp_stream_load = 1'b0;
    assign fp_stream_valid = 1'b0;
    assign fp_stream_ready = 1'b0;
    assign fp_row_exec_valid = 1'b0;
    assign fp_row_lane_active = 4'd0;
    assign fp_stream_done = 1'b0;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      fp_wb_idx_q <= '0;
      fp_wb_addr_idx_q <= '0;
      fp_wb_head_q <= 2'd0;
      fp_wb_tail_q <= 2'd0;
      fp_wb_count_q <= 3'd0;
    end else if (in_idle_accept) begin
      fp_wb_head_q <= 2'd0;
      fp_wb_tail_q <= 2'd0;
      fp_wb_count_q <= 3'd0;
    end else if (in_next_elem && fp_pipe_op && selected_fp_valid) begin
      fp_wb_addr_idx_q <= fp_wb_idx_q[fp_wb_head_q];
      fp_wb_head_q <= fp_wb_head_q + 2'd1;
      fp_wb_count_q <= fp_wb_count_q - 3'd1;
    end else if (in_fp_start && !fp_misc && selected_fp_ready && fp_pipe_op) begin
      fp_wb_idx_q[fp_wb_tail_q] <= index_q;
      fp_wb_tail_q <= fp_wb_tail_q + 2'd1;
      fp_wb_count_q <= fp_wb_count_q + 3'd1;
    end
  end

  assign stream_flag_ready = fp_stream_row_op ? fp_row_exec_valid : fp_stream_ready;
  assign stream_flag_valid = fp_stream_row_op ? fp_row_exec_valid : stream_rsp_valid;
  assign stream_flag_bits = fp_stream_row_op ? fp_misc_row_flags : stream_flags;

  assign fp_dec_flags = {fp_recognized, fp_legal, fp_scalar, fp_old, fp_widen, fp_wide_a, fp_narrow,
      fp_misc, fp_mask_result, fp_uses_vs1, fp_pipe_op, if_recognized, if_widen, if_narrow,
      fr_recognized};
  assign ft_out = {ft_recognized, ft_scalar, ft_write_vector, ft_write_scalar, ft_read_source,
      ft_operation, ft_result};
  assign fp_exec_rsp = {selected_fp_ready, selected_fp_valid, selected_fp_result, selected_fp_flags,
      fp_misc_result[sew_q[0]], fp_misc_flags[sew_q[0]]};
  assign fr_status = {fr_active, fr_ready, fr_done, fr_trap, fr_flags};
  assign fp_elem_links = {fr_vr_valid, fr_vr_write, fr_vr_rsp_ready, fr_vr_addr, fr_vr_size,
      fr_vr_wdata, fp_wb_addr_idx_q, ft_source_index, ft_destination_index};
  assign fp_stream_out = {fp_stream_active || tree_active, fp_stream_start,
      fp_stream_done, fp_stream_load,
      stream_flag_ready, stream_flag_valid, stream_flag_bits};
  assign fp_row_ops = {fp_row_vs2, fp_row_vs1, fp_row_vd};
  assign fp_row_vrf = tree_active ? {tree_rd, tree_wr, RowBits'(tree_rd_addr),
      RowBits'(tree_wr_addr), (Banks*BankBits)'(tree_wdata), (Banks*BankBits/8)'(tree_be)}
      : {fp_row_rd_valid, fp_row_wr_valid, fp_row_rd_addr, fp_row_wr_addr,
      fp_row_wdata, fp_row_be};

  logic vpu_fp_result_check, vpu_fp_result_illegal;
  assign vpu_fp_result_check = (in_fp_run && selected_fp_valid)
      || (in_next_elem && fp_pipe_op && selected_fp_valid)
      || (fp_stream_active && stream_flag_ready && stream_flag_valid)
      || (in_fp_start && fp_misc);
  assign vpu_fp_result_illegal = fp_stream_active
      ? (fp_stream_row_op ? fp_misc_row_illegal
          : fp_stream_est_op ? est_illegal_q : selected_fp_illegal)
      : (fp_misc ? fp_misc_illegal[sew_q[0]] : selected_fp_illegal);
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_REDUCE_SUM_READY, fr_rsp_valid && fr_op == 0, fr_rsp_ready)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_LEGAL_RESULT, vpu_fp_result_check, !vpu_fp_result_illegal)
endmodule

// Pipelined 1-element/cycle integer<->FP converter wrapping the 3-stage scalar
// FPU converters with a 4-credit output FIFO (zero extra FPU datapath area).
/* verilator lint_off DECLFILENAME */
module rapt_vpu_fp_int_pipe #(
    parameter bit MultiFormat = 1
) (
    input logic clock,
    input logic reset,
    input logic req_valid,
    output logic req_ready,
    input logic float_double,
    input logic to_float,
    input logic unsigned_integer,
    input logic [1:0] integer_size,
    input logic [63:0] operand,
    input logic [2:0] rm,
    output logic rsp_valid,
    input logic rsp_ready,
    output logic [63:0] result,
    output logic [4:0] flags,
    output logic illegal
);
  logic ir, iv, fr, fv, bad_request;
  logic [63:0] integer_operand, ir_data, fr_data, clipped;
  logic [4:0] ir_flags, fr_flags, clipped_flags;
  logic [2:0] inflight_q, head_q, tail_q;
  logic [2:0] double_p, dir_p, uns_p, bad_p;
  logic [2:0][1:0] size_p;
  logic [69:0] fifo_res_q[4];

  always_comb begin
    case (integer_size)
      2'd1: integer_operand = {{48{operand[15] && !unsigned_integer}}, operand[15:0]};
      2'd2: integer_operand = {{32{operand[31] && !unsigned_integer}}, operand[31:0]};
      2'd3: integer_operand = operand;
      default: integer_operand = 64'd0;
    endcase
  end
  assign bad_request = rm > 3'd4 || integer_size == 2'd0;

  wire use_double = MultiFormat && float_double;
  wire buffered = head_q != tail_q;
  wire completing = iv || fv || bad_p[2];
  wire retire = rsp_valid && rsp_ready;
  wire accept = req_valid && req_ready;
  wire enqueue = completing && (buffered || !rsp_ready);

  assign req_ready = !reset && (to_float ? ir : fr) && (inflight_q < 3'd4 || retire);
  assign rsp_valid = !reset && (buffered || completing);

  rapt_fpu_integer_to_fp #(
      .TARGET_DOUBLE(MultiFormat),
      .INT64_INPUT(1'b1),
      .MULTI_FORMAT(MultiFormat)
  ) u_to_fp (
      .clock(clock),
      .reset(reset),
      .flush(1'b0),
      .valid(accept && to_float && !bad_request),
      .ready(ir),
      .operand(integer_operand),
      .target_double(use_double),
      .int64_input(1'b1),
      .unsigned_input(unsigned_integer),
      .rounding_mode(rm),
      .result(ir_data),
      .flags(ir_flags),
      .result_valid(iv)
  );
  rapt_fpu_fp_to_int #(
      .SOURCE_DOUBLE(MultiFormat),
      .MULTI_FORMAT(MultiFormat),
      .MODULO_WORD(1'b0)
  ) u_to_int (
      .clock(clock),
      .reset(reset),
      .flush(1'b0),
      .valid(accept && !to_float && !bad_request),
      .ready(fr),
      .operand(use_double ? operand : {32'hffff_ffff, operand[31:0]}),
      .source_double(use_double),
      .unsigned_result(unsigned_integer),
      .int64_target(integer_size == 2'd3),
      .modulo_word(1'b0),
      .rounding_mode(rm),
      .result(fr_data),
      .flags(fr_flags),
      .result_valid(fv)
  );

  always_comb begin
    clipped = fr_data;
    clipped_flags = fr_flags;
    case (size_p[2])
      2'd1: begin
        clipped = {48'b0, fr_data[15:0]};
        if (uns_p[2] && fr_data > 64'd65535) begin
          clipped = 64'd65535;
          clipped_flags = 5'b10000;
        end else if (!uns_p[2] && $signed(fr_data) > 64'sd32767) begin
          clipped = 64'd32767;
          clipped_flags = 5'b10000;
        end else if (!uns_p[2] && $signed(fr_data) < -64'sd32768) begin
          clipped = 64'h8000;
          clipped_flags = 5'b10000;
        end
      end
      2'd2: clipped = {32'b0, fr_data[31:0]};
      default: ;
    endcase
  end

  wire [63:0] pipe_result = dir_p[2]
      ? (double_p[2] ? ir_data : {32'b0, ir_data[31:0]}) : clipped;
  wire [4:0] pipe_flags = dir_p[2] ? ir_flags : clipped_flags;
  wire [69:0] payload = bad_p[2] ? {1'b1, 5'd0, 64'd0} : {1'b0, pipe_flags, pipe_result};
  assign {illegal, flags, result} = buffered ? fifo_res_q[head_q[1:0]] : payload;

  always_ff @(posedge clock) begin
    if (reset) begin
      inflight_q <= 3'd0;
      head_q <= 3'd0;
      tail_q <= 3'd0;
      double_p <= 3'd0;
      dir_p <= 3'd0;
      uns_p <= 3'd0;
      bad_p <= 3'd0;
      size_p <= '0;
    end else begin
      double_p <= {double_p[1:0], use_double};
      dir_p <= {dir_p[1:0], to_float};
      uns_p <= {uns_p[1:0], unsigned_integer};
      bad_p <= {bad_p[1:0], accept && bad_request};
      size_p[0] <= integer_size;
      size_p[1] <= size_p[0];
      size_p[2] <= size_p[1];
      if (accept != retire) inflight_q <= accept ? inflight_q + 3'd1 : inflight_q - 3'd1;
      if (enqueue) tail_q <= tail_q + 3'd1;
      if (buffered && retire) head_q <= head_q + 3'd1;
    end
  end
  always_ff @(posedge clock) begin
    if (enqueue) fifo_res_q[tail_q[1:0]] <= payload;
  end
  `RAPT_SVA(clock, reset, VPU_FP_INT_PIPE_CREDITS, inflight_q <= 3'd4)
  `RAPT_SVA_NEXT(clock, reset, VPU_FP_INT_PIPE_HOLD, rsp_valid && !rsp_ready, rsp_valid && $stable
                 ({result, flags, illegal}))
endmodule
/* verilator lint_on DECLFILENAME */
