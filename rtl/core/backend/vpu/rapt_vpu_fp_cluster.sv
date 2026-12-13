`include "rapt_sva.svh"

// Floating-point vector execution cluster: FP decode, FMA/arith, div/sqrt,
// misc/estimate, format conversion, int<->fp converters, FP transfer,
// FP reduction engine, 128-bit FP row streamer, and pipelined FP writeback FIFO.
module rapt_vpu_fp_cluster #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit ShareIntFpConverters = 1,
    parameter bit Zvfhmin = 0,
    parameter int AddrBits = $clog2(32 * VLEN / 8),
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
) (
    input logic clock,
    input logic reset,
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
  logic [1:0] unused_fr_op;
  logic unused_fr_double, unused_fr_widen, unused_fr_ordered;
  /* verilator lint_on UNUSEDSIGNAL */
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
  logic fp_row_rd_valid, fp_row_wr_valid;
  logic [RowBits-1:0] fp_row_rd_addr, fp_row_wr_addr;
  logic [127:0] fp_row_vs2, fp_row_vs1, fp_row_vd;
  logic [Banks-1:0][BankBits-1:0] fp_row_wdata;
  logic [Banks-1:0][BankBits/8-1:0] fp_row_be;
  logic [1:0] fp_issue_word;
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
      .operation(unused_fr_op),
      .source_double(unused_fr_double),
      .widen(unused_fr_widen),
      .ordered_sum(unused_fr_ordered)
  );
  rapt_vpu_fp_reduce_engine #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN)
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
  // A sum reduction has one outstanding request and is in RUN by the time the FMA
  // responds. Its same-cycle request/response handshake is needed only for min/max.
  assign fr_req_ready = fr_op == 0 ? fp_ready[fr_double] : 1'b1;
  assign fr_rsp_valid = fr_active && (fr_op == 0 ? fp_valid[fr_double] : fr_req_valid);
  assign fr_result = fr_op == 0 ? fp_result[fr_double] : fp_misc_result[fr_double];
  assign fr_service_flags = fr_op == 0 ? fp_flags[fr_double] : fp_misc_flags[fr_double];
  assign fr_illegal = fr_op == 0 ? fp_illegal[fr_double] : fp_misc_illegal[fr_double];
  assign fp_exec_a = fp_widen && !fp_wide_a ? fp_expanded_a : fp_a;
  assign fp_exec_b = fp_widen ? fp_expanded_b : fp_b;

  // The row streamer shares the integer row operand registers. Selecting word zero also
  // supplies the original scalar operand for every operation on the element path.
  function automatic logic [63:0] fp_operand(input logic [63:0] lo, input logic [63:0] hi);
    logic [63:0] half;
    half = fp_issue_word[1] ? hi : lo;
    return {half[63:32], fp_issue_word[0] ? half[63:32] : half[31:0]};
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
    if (ELEN >= 64) begin : gen_multi
      logic conv_ready, conv_valid, conv_illegal;
      logic [63:0] conv_value;
      logic [4:0] conv_flags;
      rapt_vpu_int_fp_multi u_convert (
          .clock(clock),
          .reset(reset),
          .req_valid(in_fp_start && if_recognized),
          .req_ready(conv_ready),
          .float_double(if_double),
          .to_float(if_to_float),
          .unsigned_integer(if_unsigned),
          .integer_size(if_integer_size),
          .operand(a_q),
          .rm(if_rm),
          .rsp_valid(conv_valid),
          .rsp_ready(in_fp_run && if_recognized),
          .result(conv_value),
          .flags(conv_flags),
          .illegal(conv_illegal)
      );
      assign ready = {2{conv_ready}};
      assign valid = {conv_valid && if_double, conv_valid && !if_double};
      assign value = {2{conv_value}};
      assign flags = {2{conv_flags}};
      assign illegal = {2{conv_illegal}};
    end else begin : gen_single
      rapt_vpu_int_fp_shared #(
          .FloatDouble(1'b0)
      ) u_convert (
          .clock(clock),
          .reset(reset),
          .req_valid(in_fp_start && if_recognized && !if_double),
          .req_ready(ready[0]),
          .to_float(if_to_float),
          .unsigned_integer(if_unsigned),
          .integer_size(if_integer_size),
          .operand(a_q),
          .rm(if_rm),
          .rsp_valid(valid[0]),
          .rsp_ready(in_fp_run && if_recognized && !if_double),
          .result(value[0]),
          .flags(flags[0]),
          .illegal(illegal[0])
      );
      assign ready[1] = 1'b0;
      assign valid[1] = 1'b0;
      assign value[1] = 64'd0;
      assign flags[1] = 5'd0;
      assign illegal[1] = 1'b0;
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
            .req_valid(in_fp_start && if_recognized && if_select == 3'(pair_index)),
            .req_ready(if_ready[pair_index]),
            .to_float(if_to_float),
            .unsigned_integer(if_unsigned),
            .operand(a_q),
            .rm(if_rm),
            .rsp_valid(if_valid[pair_index]),
            .rsp_ready(in_fp_run && if_recognized && if_select == 3'(pair_index)),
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
  if (ELEN >= 64) begin : gen_fp_multi
    logic [63:0] misc_result, estimate_result, arith_result;
    logic [4:0] misc_flags, estimate_flags, arith_flags;
    logic misc_illegal, estimate_illegal, estimate_selected;
    logic misc_double, arith_double, arith_elem, arith_ready, arith_valid, arith_illegal;
    assign misc_double = fr_active ? fr_double : sew_q[0];
    assign estimate_selected = !fr_active
        && (fp_misc_operation == 4'd12 || fp_misc_operation == 4'd13);
    rapt_vpu_fp_misc_multi u_misc (
        .double_precision(misc_double),
        .a(fr_active ? fr_a : fp_a),
        .b(fr_active ? fr_b : fp_b),
        .operation(fr_active ? (fr_op == 2'd2 ? 4'd1 : 4'd0) : fp_misc_operation),
        .result(misc_result),
        .flags(misc_flags),
        .illegal(misc_illegal)
    );
    rapt_vpu_fp_estimate_multi u_estimate (
        .double_precision(sew_q[0]),
        .operand(fp_a),
        .reciprocal_sqrt(fp_misc_operation == 4'd13),
        .rm(frm),
        .result(estimate_result),
        .flags(estimate_flags),
        .illegal(estimate_illegal)
    );
    assign fp_misc_result = {2{estimate_selected ? estimate_result : misc_result}};
    assign fp_misc_flags = {2{estimate_selected ? estimate_flags : misc_flags}};
    assign fp_misc_illegal = {2{estimate_selected ? estimate_illegal : misc_illegal}};
    assign arith_double = fr_active ? fr_double : d_size_q[0];
    assign arith_elem = !if_recognized && !fp_divsqrt && !fp_misc && !fp_convert && d_size_q[1];
    rapt_vpu_fp_arith_multi #(
        .Pipelined(1'b1)
    ) u_arith (
        .clock(clock),
        .reset(reset),
        .req_valid((fr_active && fr_req_valid && fr_op == 2'd0)
            || (in_fp_start && arith_elem) || fp_stream_valid),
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
        .rsp_ready((fr_active && fr_op == 2'd0)
            || (in_fp_run && arith_elem)
            || (in_next_elem && fp_pipe_op && selected_fp_valid) || fp_stream_ready),
        .result(arith_result),
        .flags(arith_flags),
        .illegal(arith_illegal)
    );
    assign fp_ready = {2{arith_ready}};
    assign fp_valid = {arith_valid && arith_double, arith_valid && !arith_double};
    assign fp_result = {2{arith_result}};
    assign fp_flags = {2{arith_flags}};
    assign fp_illegal = {2{arith_illegal}};
  end else begin : gen_fp_single
    logic [63:0] misc_result, estimate_result;
    logic [4:0] misc_flags, estimate_flags;
    logic misc_illegal, estimate_illegal, estimate_selected;
    assign estimate_selected = !fr_active
        && (fp_misc_operation == 4'd12 || fp_misc_operation == 4'd13);
    rapt_vpu_fp_misc #(
        .Double(1'b0)
    ) u_misc (
        .a(fr_active ? fr_a : fp_a),
        .b(fr_active ? fr_b : fp_b),
        .operation(fr_active ? (fr_op == 2'd2 ? 4'd1 : 4'd0) : fp_misc_operation),
        .result(misc_result),
        .flags(misc_flags),
        .illegal(misc_illegal)
    );
    rapt_vpu_fp_estimate #(
        .Double(1'b0)
    ) u_estimate (
        .operand(fp_a),
        .reciprocal_sqrt(fp_misc_operation == 4'd13),
        .rm(frm),
        .result(estimate_result),
        .flags(estimate_flags),
        .illegal(estimate_illegal)
    );
    assign fp_misc_result[0] = estimate_selected ? estimate_result : misc_result;
    assign fp_misc_flags[0] = estimate_selected ? estimate_flags : misc_flags;
    assign fp_misc_illegal[0] = estimate_selected ? estimate_illegal : misc_illegal;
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
                && !fp_convert && d_size_q == 2'd2) || fp_stream_valid),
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
            || (in_next_elem && fp_pipe_op && selected_fp_valid) || fp_stream_ready),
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
        .Zvfhmin(Zvfhmin)
    ) u_convert (
        .clock(clock),
        .reset(reset),
        .req_valid(in_fp_start && fp_convert),
        .req_ready(convert_ready),
        .req_widen(fp_widen),
        .req_half(sew_q == 2'd1),
        .operand(fp_a),
        .rm(fp_odd ? 3'd6 : frm),
        .rsp_valid(convert_valid),
        .rsp_ready(in_fp_run && fp_convert),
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
  // All FMA-family vector instructions with equal FP32/FP64 widths share this port.
  // Reductions and format changes retain their original operand sequencing.
  assign fp_stream_start = RowPort128 && in_decode && raw_fp_legal && !bad_group
      && !fp_misc && !fp_divsqrt && !fp_convert && !fp_widen && !fp_narrow
      && XLEN'(vstart) < vl;
  if (RowPort128) begin : g_fp_stream
    localparam int FpIndexBits = $clog2(VLEN / 4) + 1;
    rapt_vpu_fp_stream #(
        .VLEN(VLEN)
    ) u_stream (
        .clock(clock),
        .reset(reset),
        .start(fp_stream_start),
        .active(fp_stream_active),
        .double_precision(vtype_sew[0]),
        .masked(!insn[25]),
        .vector_vs1(fp_uses_vs1 && !fp_scalar),
        .uses_vd(fp_old),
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
        .issue_word(fp_issue_word),
        .req_valid(fp_stream_valid),
        .req_ready(fp_ready[d_size_q[0]]),
        .rsp_valid(fp_valid[d_size_q[0]]),
        .rsp_ready(fp_stream_ready),
        .result(fp_result[d_size_q[0]]),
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
    assign fp_issue_word = '0;
    assign fp_stream_load = 1'b0;
    assign fp_stream_valid = 1'b0;
    assign fp_stream_ready = 1'b0;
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
  assign fp_stream_out = {fp_stream_active, fp_stream_start, fp_stream_done, fp_stream_load,
      fp_stream_ready, fp_valid[d_size_q[0]], fp_flags[d_size_q[0]]};
  assign fp_row_ops = {fp_row_vs2, fp_row_vs1, fp_row_vd};
  assign fp_row_vrf = {fp_row_rd_valid, fp_row_wr_valid, fp_row_rd_addr, fp_row_wr_addr,
      fp_row_wdata, fp_row_be};

  logic vpu_fp_result_check;
  assign vpu_fp_result_check = (in_fp_run && selected_fp_valid)
      || (in_next_elem && fp_pipe_op && selected_fp_valid)
      || (fp_stream_ready && selected_fp_valid) || (in_fp_start && fp_misc);
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_REDUCE_SUM_READY, fr_rsp_valid && fr_op == 0, fr_rsp_ready)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_LEGAL_RESULT, vpu_fp_result_check,
                  fp_misc ? !fp_misc_illegal[sew_q[0]] : !selected_fp_illegal)
endmodule
