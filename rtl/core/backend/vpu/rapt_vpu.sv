`include "rapt_sva.svh"

// Standalone, head-authorized vector engine. Host register access is an idle-only
// debug/context interface, not an ISA bypass available during execution.
module rapt_vpu #(
    parameter bit ScalarFpAtHead = 0,
    parameter bit FastHandshake = 0,
    parameter bit FastResponse = FastHandshake,
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int TagBits = 10,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit OptimizeOperandReads = 1,
    parameter bit CachePredicate = 1,
    parameter bit ShareIntFpConverters = 1,
    parameter bit PackLogic = 1,
    parameter bit Zvbb = 0,
    parameter bit Zvfhmin = 0,
    parameter bit Zvkt = 0,
    parameter bit MisalignedMemory = 0,
    parameter int AddrBits = $clog2(32 * VLEN / 8)
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    reset,
    input logic vector_enabled,
    input logic retire_cfg_valid,
    input logic [$clog2(VLEN)+9:0] retire_cfg,
    output logic [$clog2(VLEN)+9:0] arch_cfg,
    input logic cmd_valid,
    output logic cmd_ready,
    input logic [TagBits-1:0] cmd_tag,
    input logic [31:0] cmd_insn,
    input logic [XLEN-1:0] cmd_rs1,
    cmd_rs2,
    input logic [63:0] cmd_frs1,
    input logic [2:0] cmd_frm,
    input logic cmd_fp_enabled,
    input logic authorize_valid,
    output logic authorize_ready,
    input logic [TagBits-1:0] authorize_tag,
    input logic kill_valid,
    input logic [TagBits-1:0] kill_tag,
    output logic cancelled,
    kill_blocked,
    busy,
    output logic rsp_valid,
    input logic rsp_ready,
    output logic [TagBits-1:0] rsp_tag,
    output logic rsp_trap,
    output logic [XLEN-1:0] rsp_cause,
    rsp_tval,
    output logic [4:0] rsp_rd,
    output logic [XLEN-1:0] rsp_result,
    output logic rsp_dirty,
    output logic [4:0] rsp_fflags,
    output logic rsp_fp_dirty,
    output logic rsp_fp_write,
    output logic [63:0] rsp_fp_result,
    output logic mem_valid,
    input logic mem_ready,
    output logic mem_write,
    mem_probe,
    output logic [XLEN-1:0] mem_addr,
    output logic [1:0] mem_size,
    output logic [63:0] mem_wdata,
    output logic [TagBits-1:0] mem_tag,
    output logic [$clog2(VLEN):0] mem_index,
    output logic [2:0] mem_field,
    input logic mem_rsp_valid,
    output logic mem_rsp_ready,
    input logic [TagBits-1:0] mem_rsp_tag,
    input logic [$clog2(VLEN):0] mem_rsp_index,
    input logic [2:0] mem_rsp_field,
    input logic mem_rsp_probe,
    input logic [63:0] mem_rdata,
    input logic mem_fault,
    mem_non_idempotent,
    input logic [XLEN-1:0] mem_cause,
    mem_tval,
    output logic mem_response_dropped,
    input logic host_valid,
    output logic host_ready,
    input logic host_write,
    input logic [AddrBits-1:0] host_addr,
    input logic [1:0] host_size,
    input logic [63:0] host_wdata,
    output logic host_rsp_valid,
    input logic host_rsp_ready,
    output logic [63:0] host_rdata
);
  localparam int IndexBits = $clog2(VLEN) + 1;
  localparam int RowBits = $clog2(32 * VLEN / BankBits / Banks);
  localparam bit RowPort128 = Banks == 2 && BankBits == 64 && VLEN >= 128;
  localparam bit RowSimd = PackLogic && RowPort128 && VLEN == 128;
  localparam int HiBank = Banks > 1 ? 1 : 0;
  typedef struct packed {
    logic [31:0] insn;
    logic [XLEN-1:0] rs1, rs2;
    logic [63:0] frs1;
    logic [2:0] frm;
    logic fp_enabled;
  } command_t;
  typedef struct packed {
    logic trap;
    logic [XLEN-1:0] cause, tval;
    logic [4:0] rd;
    logic [XLEN-1:0] value;
    logic dirty;
    logic [4:0] fflags;
    logic fp_dirty;
    logic fp_write;
    logic [63:0] fp_value;
  } result_t;
  typedef enum logic [5:0] {
    IDLE,
    DECODE,
    CSR,
    CHECK,
    NEXT_ELEMENT,
    MASK_REQ,
    MASK_RSP,
    A_REQ,
    A_RSP,
    B_REQ,
    B_RSP,
    FILL_WORD,
    WRITE_REQ,
    WRITE_RSP,
    FINISH,
    COMPLETE,
    MEMORY_START,
    MEMORY_RUN,
    MULDIV_START,
    MULDIV_RUN,
    OLD_REQ,
    OLD_RSP,
    MASK_WRITE_START,
    MASK_WRITE_RUN,
    REDUCE_START,
    REDUCE_RUN,
    MOVE_START,
    MOVE_RUN,
    SCALAR_CHECK,
    SCALAR_REQ,
    SCALAR_RSP,
    SCAN_START,
    SCAN_RUN,
    SLIDE_ROUTE,
    GATHER_ROUTE,
    FP_START,
    FP_RUN,
    FP_PIPE_WB,
    FP_STREAM,
    FT_ROUTE,
    FT_REQ,
    FT_RSP,
    FR_START,
    FR_RUN,
    ROW_MASK_REQ,
    ROW_MASK_RSP,
    ROW_FILL,
    ROW_A_REQ,
    ROW_B_REQ,
    ROW_OLD_REQ,
    ROW_WRITE,
    ROW_MUL_LO,
    ROW_MUL_HI,
    ROW_MUL_OLD,
    ROW_MUL_DRAIN,
    ROW_CMP_OLD_REQ,
    ROW_SCAN_RSP,
    ROW_RESIZE,
    ROW_REDUCE,
    ROW_FOLD,
    ROW_SLIDE_NEXT
  } state_t;
  state_t state, execute_state;
  command_t command_in, engine_command, command_q;
  logic [31:0] instruction_q;
  result_t result_q, response;
  logic owner_ready, owner_busy, engine_valid, engine_ready, result_ready, dropped, host_pending;
  logic [TagBits-1:0] engine_tag, tag_q;
  logic [IndexBits-1:0] index_q, iota_count_q, element_vlmax;
  logic [1:0] sew_q, a_size_q, d_size_q, g_a_size, g_d_size, d_extend_shift;
  logic [5:0] d_alu_op;
  logic [3:0] d_fixed_op;
  logic [63:0] a_q, b_q, old_q, md_result_q, fp_result_q, row_a_hi_q, row_b_hi_q, row_old_hi_q;
  logic [63:0] a_input, b_input, scalar_b, b_init;
  logic [XLEN-1:0] scalar_rd_val;
  logic [4:0] fp_element_flags;
  logic [7:0] packed_predicate_q, cached_predicate, live_mask_byte;
  logic mask_q, enabled_q, saturated_q, prefix_seen_q, packed_q, merge_skip_reads, geometry_legal;
  logic d_config, d_csr, d_integer, d_memory, d_src_vector, d_vs2, d_merge, d_illegal;
  logic d_muldiv, d_mac, d_mask_result, d_mask_logic, d_carry, d_widen, d_wide_a, d_narrow;
  logic d_extend, d_a_signed, d_b_signed, d_fixed, d_fraction, d_iota, d_compress, d_slide;
  logic d_gather, d_gather16, d_mask_prefix, d_mask_scan, d_scalar_move, d_element_index;
  logic d_move, d_reduce, raw_narrow, raw_widen, raw_wide_a, raw_mask_result, raw_src_vector;
  logic fp_recognized, fp_legal, fp_scalar, fp_old, fp_widen, fp_wide_a, fp_narrow, fp_misc;
  logic fp_mask_result, fp_uses_vs1, fp_pipe_op, if_recognized, if_widen, if_narrow, fr_recognized;
  logic ft_recognized, ft_scalar, ft_write_vector, ft_write_scalar, ft_read_source;
  logic [2:0] ft_operation, fp_wb_count_q;
  logic [63:0] ft_result, selected_fp_result, fp_misc_result_sel;
  logic [4:0] selected_fp_flags, fp_misc_flags_sel, fr_flags, fp_stream_rsp_flags;
  logic selected_fp_ready, selected_fp_valid, fr_active, fr_ready, fr_done, fr_trap;
  logic fp_stream_active, fp_stream_start, fp_stream_done, fp_stream_load, fp_stream_ready;
  logic fp_stream_rsp_valid, fp_row_rd_valid, fp_row_wr_valid;
  logic [RowBits-1:0] fp_row_rd_addr, fp_row_wr_addr;
  logic [127:0] fp_row_vs2, fp_row_vs1, fp_row_vd;
  logic [Banks-1:0][BankBits-1:0] fp_row_wdata;
  logic [Banks-1:0][BankBits/8-1:0] fp_row_be;
  logic word_simd_op, row_simd_op, row_mul_op, row_resize_op, row_reduce_op, row_gather_op;
  logic slide_pair, read_b_first, row_b_ready, cmp_read_old, gather_in_range, row_single_source;
  logic three_reads, row_more, need_high, resize_b_hi_sel, mul_low_issue, row_scan_decode;
  logic scan_illegal, scan_read_v0, row_first_read, row_decode_zero, row_fill_done, row_write_done;
  logic row_mul_write_done, resize_fire, resize_done, fold_done, seed_once, row_sat;
  logic v0_cache_valid_q, packed_old, row_scan_missing, row_vrf_access;
  logic [7:0] seed_be, packed_mask_data, packed_byte_enable, packed_byte_enable_hi, row_scan_value;
  logic [63:0] seed_word, packed_result, packed_result_hi, mul_src_lo, mul_src_hi;
  logic [IndexBits-1:0] next_word, next_row_index;
  logic [3:0] packed_count;
  logic [Banks-1:0] row_vrf_rd_valid, row_vrf_wr_valid, row_vrf_rsp_ready;
  logic [Banks-1:0][RowBits-1:0] row_vrf_rd_row, row_vrf_wr_row;
  logic [Banks-1:0][BankBits-1:0] row_vrf_wdata;
  logic [Banks-1:0][BankBits/8-1:0] row_vrf_be;
  logic fixed_saturated, slide_write, slide_read, slide_scalar, md_ready, md_valid;
  logic mw_ready, mw_done, s_ready, s_done, s_trap, c_ready, c_done, c_trap;
  logic c_row_access, c_row_write, c_row_rd_valid, r_ready, r_done, r_trap;
  logic m_ready, m_done, m_trap, m_update, m_fof;
  logic [63:0] md_result, md_addend, elem_rdata;
  logic [XLEN-1:0] s_value, m_cause, m_tval, m_vl;
  logic [$clog2(VLEN)-1:0] m_vstart;
  logic [RowBits-1:0] c_copy_row, c_copy_rd_row;
  logic elem_valid, elem_ready, elem_write, elem_rsp_valid, elem_rsp_ready;
  logic mask_cache_hit, mask_event, mask_value, bad_group;
  logic [XLEN-1:0] cfg_type, cfg_avl, cfg_result, csr_rdata, csr_wdata, csr_operand;
  logic cfg_max, cfg_keep, unused_cfg_illegal, csr_write, csr_illegal, csr_dirty;
  logic [XLEN-1:0] vtype, sub_vtype, vl;
  logic [$clog2(VLEN)-1:0] vstart;
  logic [1:0] vxrm;
  /* verilator lint_off UNUSEDSIGNAL */
  logic vxsat;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [Banks-1:0] bank_valid, bank_ready, bank_write, bank_rsp_valid, bank_rsp_ready;
  logic [Banks-1:0] bank_rd_ready, bank_wr_ready;
  logic [Banks-1:0][RowBits-1:0] bank_row;
  logic [Banks-1:0][BankBits-1:0] bank_wdata, bank_rdata;
  logic [Banks-1:0][BankBits/8-1:0] bank_be;
  logic [AddrBits+3*IndexBits+68:0] fp_elem_links;
  logic [192:0] md_simd_req;
  logic [136:0] elem_row_links;
  int signed element_lm;
  int unsigned element_capacity;

  // vmerge uses v0 as data, so neither source read may depend on it under Zvkt.
  assign merge_skip_reads = OptimizeOperandReads && !Zvkt && d_merge;
  assign command_in = {cmd_insn, cmd_rs1, cmd_rs2, cmd_frs1, cmd_frm, cmd_fp_enabled};
  // Keep a local instruction register for decoder fanout; operands and tag
  // stay in the owner's command storage until response acceptance.
  // In the core the registered FP address belongs to the irrevocable head.
  // Its committed register value is stable throughout execution. Standalone
  // command streams carry the FP value in the owner's original payload.
  wire [63:0] scalar_fp = ScalarFpAtHead ? cmd_frs1 : engine_command.frs1;
  wire [2:0] live_frm = ScalarFpAtHead ? cmd_frm : engine_command.frm;
  wire live_fp_enabled = ScalarFpAtHead ? cmd_fp_enabled : engine_command.fp_enabled;
  assign command_q = {instruction_q, engine_command.rs1, engine_command.rs2, scalar_fp, live_frm,
      live_fp_enabled};
  assign tag_q = engine_tag;
  assign cmd_ready = owner_ready && !host_pending && !host_valid;
  assign busy = owner_busy || host_pending;
  assign engine_ready = state == IDLE;
  assign {rsp_trap, rsp_cause, rsp_tval, rsp_rd, rsp_result, rsp_dirty, rsp_fflags, rsp_fp_dirty,
          rsp_fp_write, rsp_fp_result} = response;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [7:0][15:0] bank_pairs = 128'(bank_rdata);
  wire [63:0] bank_lo64 = 64'(bank_rdata[0]);
  wire [63:0] bank_hi64 = 64'(bank_rdata[HiBank]);
  /* verilator lint_on UNUSEDSIGNAL */

  rapt_vpu_owner #(
      .TagBits(TagBits),
      .CommandBits($bits(command_t)),
      .ResultBits($bits(result_t)),
      .DirectIssue(FastHandshake),
      .BypassDone(FastResponse)
  ) u_owner (
      .clock(clock),
      .reset(reset),
      .cmd_valid(cmd_valid && !host_pending && !host_valid),
      .cmd_ready(owner_ready),
      .cmd_tag(cmd_tag),
      .cmd_payload(command_in),
      .authorize_valid(authorize_valid),
      .authorize_ready(authorize_ready),
      .authorize_tag(authorize_tag),
      .kill_valid(kill_valid),
      .kill_tag(kill_tag),
      .cancelled(cancelled),
      .kill_blocked(kill_blocked),
      .busy(owner_busy),
      .engine_valid(engine_valid),
      .engine_ready(engine_ready),
      .engine_tag(engine_tag),
      .engine_payload(engine_command),
      .result_valid(state == COMPLETE),
      .result_ready(result_ready),
      .result_tag(tag_q),
      .result_payload(result_q),
      .result_dropped(dropped),
      .rsp_valid(rsp_valid),
      .rsp_ready(rsp_ready),
      .rsp_tag(rsp_tag),
      .rsp_payload(response)
  );
  rapt_vpu_decode #(
      .Zvbb(Zvbb)
  ) u_decode (
      .insn(command_q.insn),
      .is_config(d_config),
      .is_csr(d_csr),
      .is_integer(d_integer),
      .is_memory(d_memory),
      .is_reduce(d_reduce),
      .is_move(d_move),
      .is_scalar_move(d_scalar_move),
      .element_index(d_element_index),
      .is_mask_scan(d_mask_scan),
      .mask_prefix(d_mask_prefix),
      .iota(d_iota),
      .compress(d_compress),
      .slide(d_slide),
      .gather(d_gather),
      .gather16(d_gather16),
      .src_vector(raw_src_vector),
      .uses_vs2(d_vs2),
      .merge(d_merge),
      .muldiv(d_muldiv),
      .mac(d_mac),
      .mask_result(raw_mask_result),
      .mask_logic(d_mask_logic),
      .carry(d_carry),
      .widen(raw_widen),
      .wide_a(raw_wide_a),
      .narrow(raw_narrow),
      .extend(d_extend),
      .a_signed(d_a_signed),
      .b_signed(d_b_signed),
      .extend_shift(d_extend_shift),
      .alu_op(d_alu_op),
      .fixed_point(d_fixed),
      .fraction(d_fraction),
      .fixed_op(d_fixed_op),
      .illegal(d_illegal)
  );
  assign d_narrow = if_recognized ? if_narrow : fp_recognized ? fp_narrow : raw_narrow;
  assign d_widen = if_recognized ? if_widen : fp_recognized ? fp_widen : raw_widen;
  assign d_wide_a = fp_recognized ? fp_wide_a : raw_wide_a;
  assign d_mask_result = fp_recognized ? fp_mask_result : raw_mask_result;
  assign d_src_vector = fp_recognized ? (fp_uses_vs1 && !fp_scalar) : raw_src_vector;

  wire [8:0] fp_state_oh = {state == IDLE && engine_valid && engine_ready, state == FT_RSP,
      state == FR_RUN, state == FR_START, state == FP_STREAM, state == NEXT_ELEMENT,
      state == FP_RUN, state == FP_START, state == DECODE};
  logic [14:0] fp_dec_flags;
  logic [71:0] ft_out;
  logic [139:0] fp_exec_rsp;
  logic [8:0] fr_status;
  logic [10:0] fp_stream_out;
  logic [383:0] fp_row_ops;
  logic [2*RowBits+Banks*BankBits+Banks*(BankBits/8)+1:0] fp_row_vrf;
  assign {fp_recognized, fp_legal, fp_scalar, fp_old, fp_widen, fp_wide_a, fp_narrow, fp_misc,
          fp_mask_result, fp_uses_vs1, fp_pipe_op, if_recognized, if_widen, if_narrow,
          fr_recognized} = fp_dec_flags;
  assign {ft_recognized, ft_scalar, ft_write_vector, ft_write_scalar, ft_read_source, ft_operation,
          ft_result} = ft_out;
  assign {selected_fp_ready, selected_fp_valid, selected_fp_result, selected_fp_flags,
          fp_misc_result_sel, fp_misc_flags_sel} = fp_exec_rsp;
  assign {fr_active, fr_ready, fr_done, fr_trap, fr_flags} = fr_status;
  assign {fp_stream_active, fp_stream_start, fp_stream_done, fp_stream_load, fp_stream_ready,
          fp_stream_rsp_valid, fp_stream_rsp_flags} = fp_stream_out;
  assign {fp_row_vs2, fp_row_vs1, fp_row_vd} = fp_row_ops;
  assign {fp_row_rd_valid, fp_row_wr_valid, fp_row_rd_addr, fp_row_wr_addr, fp_row_wdata,
          fp_row_be} = fp_row_vrf;
  rapt_vpu_fp_cluster #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .ShareIntFpConverters(ShareIntFpConverters),
      .Zvfhmin(Zvfhmin),
      .AddrBits(AddrBits)
  ) u_fp_cluster (
      .clock(clock),
      .reset(reset),
      .fp_cmd_in({command_q.insn, command_q.frs1, command_q.frm, command_q.fp_enabled}),
      .fp_csr_in({enabled_q, vtype[5:3], vtype[XLEN-1], sub_vtype, vl, vstart, element_vlmax}),
      .fp_meta_in({sew_q, d_size_q, index_q, mask_q, bad_group}),
      .op_a({row_a_hi_q, a_q}),
      .op_b({row_b_hi_q, b_q}),
      .op_old({row_old_hi_q, old_q}),
      .fp_state_oh(fp_state_oh),
      .fp_elem_fb({elem_ready, elem_rsp_valid, elem_rdata}),
      .fp_bank_fb({bank_rd_ready, bank_wr_ready, bank_rsp_valid, bank_lo64, bank_hi64}),
      .fp_dec_flags(fp_dec_flags),
      .ft_out(ft_out),
      .fp_exec_rsp(fp_exec_rsp),
      .fp_wb_count_q(fp_wb_count_q),
      .fr_status(fr_status),
      .fp_elem_links(fp_elem_links),
      .fp_stream_out(fp_stream_out),
      .fp_row_ops(fp_row_ops),
      .fp_row_vrf(fp_row_vrf)
  );

  always_comb begin
    element_lm = int'($signed(vtype[2:0]));
    element_capacity = VLEN >> (int'(vtype[5:3]) + 3);
    element_vlmax = IndexBits'(element_lm >= 0 ? element_capacity << element_lm
        : element_capacity >> (-element_lm));
  end
  rapt_vpu_geometry #(
      .ELEN(ELEN)
  ) u_geometry (
      .vtype(vtype[7:0]),
      .vd(command_q.insn[11:7]),
      .vs2(command_q.insn[24:20]),
      .vs1(command_q.insn[19:15]),
      .uses_vs2(ft_recognized ? ft_operation != 1 && ft_operation != 3 : d_vs2),
      .src_vector(d_src_vector),
      .masked(!command_q.insn[25]),
      .mask_result(d_mask_result),
      .mask_logic(d_mask_logic),
      .mask_source(d_iota),
      .compress(d_compress),
      .slide_up((d_slide && !command_q.insn[26]) || (ft_recognized && ft_operation == 4)),
      .gather(d_gather),
      .gather16(d_gather16),
      .widen(d_widen),
      .wide_a(d_wide_a),
      .narrow(d_narrow),
      .extend(d_extend),
      .extend_shift(d_extend_shift),
      .a_size(g_a_size),
      .d_size(g_d_size),
      .legal(geometry_legal)
  );

  wire fp_slide1 = ft_recognized && (ft_operation == 3'd4 || ft_operation == 3'd5);
  wire [63:0] fp_slide_scalar = vtype[4:3] == 2'd2
      ? (command_q.frs1[63:32] == 32'hffffffff ? {32'd0, command_q.frs1[31:0]} : 64'h7fc00000)
      : command_q.frs1;
  wire [24:0] row_dec_flags = {d_integer, d_narrow, d_widen, d_wide_a, d_fixed, d_fraction, d_carry,
      d_muldiv, d_mac, d_merge, d_vs2, d_src_vector, d_mask_result, d_reduce, d_gather, d_slide,
      d_mask_scan, d_a_signed, d_b_signed, d_illegal, fp_recognized, d_mask_logic, d_mask_prefix,
      fp_slide1, fp_legal};
  wire [17:0] row_state_oh = {state == DECODE, state == ROW_MASK_REQ,
      state == ROW_MASK_RSP, state == ROW_FILL, state == ROW_A_REQ, state == ROW_B_REQ,
      state == ROW_OLD_REQ, state == ROW_WRITE, state == ROW_MUL_LO, state == ROW_MUL_HI,
      state == ROW_MUL_OLD, state == ROW_MUL_DRAIN, state == ROW_RESIZE, state == ROW_REDUCE,
      state == ROW_FOLD, state == ROW_SLIDE_NEXT, state == ROW_CMP_OLD_REQ, state == ROW_SCAN_RSP};
  logic [32:0] row_ctrl_flags;
  logic [2*IndexBits+363:0] row_data_out;
  logic [3*Banks+2*Banks*RowBits+Banks*BankBits+Banks*(BankBits/8):0] row_vrf_out;
  assign {word_simd_op, row_simd_op, row_mul_op, row_resize_op, row_reduce_op, row_gather_op,
          slide_pair, read_b_first, row_b_ready, cmp_read_old, gather_in_range, row_single_source,
          three_reads, row_more, need_high, resize_b_hi_sel, mul_low_issue, row_scan_decode,
          scan_illegal, scan_read_v0, row_first_read, row_decode_zero, row_fill_done,
          row_write_done, row_mul_write_done, resize_fire, resize_done, fold_done, seed_once,
          row_sat, v0_cache_valid_q, packed_old, row_scan_missing} = row_ctrl_flags;
  assign {packed_count, packed_mask_data, packed_result, packed_result_hi, packed_byte_enable,
          packed_byte_enable_hi, seed_be, seed_word, next_word, next_row_index, mul_src_lo,
          mul_src_hi, row_scan_value} = row_data_out;
  assign {row_vrf_access, row_vrf_rd_valid, row_vrf_rd_row, row_vrf_rsp_ready, row_vrf_wr_valid,
          row_vrf_wr_row, row_vrf_wdata, row_vrf_be} = row_vrf_out;
  wire state_t row_begin = row_gather_op ? (gather_in_range ? A_REQ : ROW_FILL)
      : read_b_first ? ROW_B_REQ : cmp_read_old ? ROW_CMP_OLD_REQ
      : d_vs2 ? ROW_A_REQ : d_src_vector ? ROW_B_REQ : ROW_FILL;

  wire [Banks-1:0] elem_rd_valid = bank_valid & ~bank_write;
  wire [Banks-1:0] elem_wr_valid = bank_valid & bank_write;
  for (genvar b = 0; b < Banks; b++) begin : g_bank_ready
    assign bank_ready[b] = bank_write[b] ? bank_wr_ready[b] : bank_rd_ready[b];
  end
  wire [Banks-1:0] vrf_rd_valid = fp_stream_active ? {Banks{fp_row_rd_valid}}
      : c_row_access ? {Banks{c_row_rd_valid}}
      : row_vrf_access ? row_vrf_rd_valid : elem_rd_valid;
  wire [Banks-1:0][RowBits-1:0] vrf_rd_row = fp_stream_active ? {Banks{fp_row_rd_addr}}
      : c_row_access ? {Banks{c_copy_rd_row}}
      : row_vrf_access ? row_vrf_rd_row : bank_row;
  wire [Banks-1:0] vrf_rsp_ready = fp_stream_active ? '1
      : c_row_access ? {Banks{c_row_write}}
      : row_vrf_access ? row_vrf_rsp_ready : bank_rsp_ready;
  wire [Banks-1:0] vrf_wr_valid = fp_stream_active ? {Banks{fp_row_wr_valid}}
      : c_row_access ? {Banks{c_row_write}}
      : row_vrf_access ? row_vrf_wr_valid : elem_wr_valid;
  wire [Banks-1:0][RowBits-1:0] vrf_wr_row = fp_stream_active ? {Banks{fp_row_wr_addr}}
      : c_row_access ? {Banks{c_copy_row}}
      : row_vrf_access ? row_vrf_wr_row : bank_row;
  wire [Banks-1:0][BankBits-1:0] vrf_wr_wdata = fp_stream_active ? fp_row_wdata
      : c_row_access ? bank_rdata
      : row_vrf_access ? row_vrf_wdata : bank_wdata;
  wire [Banks-1:0][BankBits/8-1:0] vrf_wr_be = fp_stream_active ? fp_row_be
      : c_row_access ? '1
      : row_vrf_access ? row_vrf_be : bank_be;

  rapt_vpu_row_simd #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .OptimizeOperandReads(OptimizeOperandReads),
      .CachePredicate(CachePredicate),
      .PackLogic(PackLogic),
      .Zvbb(Zvbb)
  ) u_row_simd (
      .clock(clock),
      .reset(reset),
      .kill_valid(kill_valid),
      .row_cmd_in({command_q.insn, command_q.rs1, d_fixed_op, d_alu_op}),
      .row_dec_flags(row_dec_flags),
      .row_csr_in({enabled_q, bad_group, vtype[XLEN-1], vtype[7:0], vl, vstart, vxrm,
          element_vlmax}),
      .row_exec_in({sew_q, a_size_q, g_d_size, index_q, packed_q, packed_predicate_q}),
      .op_a({row_a_hi_q, a_q}),
      .op_b({row_b_hi_q, b_q}),
      .op_old({row_old_hi_q, old_q}),
      .elem_row_links(elem_row_links),
      .row_bank_fb({bank_rd_ready, bank_wr_ready, bank_rsp_valid, bank_rdata}),
      .vrf_wr_snoop({vrf_wr_valid, vrf_wr_row, vrf_wr_wdata, vrf_wr_be}),
      .row_state_oh(row_state_oh),
      .gather_a_fire(state == A_REQ && elem_ready),
      .row_ctrl_flags(row_ctrl_flags),
      .row_data_out(row_data_out),
      .md_simd_req(md_simd_req),
      .row_vrf_out(row_vrf_out)
  );

  assign execute_state = packed_q ? (packed_old ? OLD_REQ : WRITE_REQ)
      : ft_recognized ? FT_ROUTE : fp_recognized ? (fp_old ? OLD_REQ : FP_START)
      : d_mask_result ? MASK_WRITE_START : d_mac ? OLD_REQ : d_muldiv ? MULDIV_START : WRITE_REQ;

  wire idle_is_config = engine_command.insn[6:0] == 7'h57
      && engine_command.insn[14:12] == 3'b111
      && (!engine_command.insn[31] || engine_command.insn[31:30] == 2'b11
          || engine_command.insn[31:25] == 7'b1000000);
  wire idle_cfg_fast = state == IDLE && engine_valid && engine_ready
      && vector_enabled && idle_is_config;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [31:0] cfg_insn = idle_cfg_fast ? engine_command.insn : command_q.insn;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    bad_group = !geometry_legal || ((d_iota || d_compress) && vstart != 0)
        || (d_mask_prefix && (vstart != 0
        || command_q.insn[11:7] == command_q.insn[24:20]
        || (!command_q.insn[25] && command_q.insn[11:7] == 0)));
    // Only the reduction source spans LMUL registers. Seed and destination are scalars.
    if (row_reduce_op) begin
      bad_group = vstart != 0 || vl > XLEN'(VLEN)
          || (!vtype[2] && |(command_q.insn[22:20] & ((3'd1 << vtype[1:0]) - 1'b1)));
    end
    cfg_type = XLEN'(cfg_insn[30:20]);
    cfg_avl = command_q.rs1;
    cfg_max = cfg_insn[19:15] == 0 && cfg_insn[11:7] != 0;
    cfg_keep = cfg_insn[19:15] == 0 && cfg_insn[11:7] == 0;
    if (cfg_insn[31:30] == 2'b11) begin
      cfg_type = XLEN'(cfg_insn[29:20]);
      cfg_avl = XLEN'(cfg_insn[19:15]);
      cfg_max = 0;
      cfg_keep = 0;
    end else if (cfg_insn[31]) cfg_type = command_q.rs2;
    csr_operand = command_q.insn[14] ? XLEN'(command_q.insn[19:15]) : command_q.rs1;
    csr_write = command_q.insn[13:12] == 1 || command_q.insn[19:15] != 0;
    csr_wdata = csr_operand;
    case (command_q.insn[13:12])
      2: csr_wdata = csr_rdata | csr_operand;
      3: csr_wdata = csr_rdata & ~csr_operand;
      default: ;
    endcase
  end
  wire decode_csr_exec = state == DECODE && enabled_q && !d_illegal && !fp_recognized && d_csr;
  // The owner already holds the instruction and operands. Start the memory
  // legality check on authorized issue, unless a retiring vset changes VL.
  wire idle_memory_start = state == IDLE && engine_valid && vector_enabled
      && !retire_cfg_valid && engine_command.insn[6:0] inside {7'h07, 7'h27};
  wire decode_memory_start = state == DECODE && enabled_q && !d_illegal && !fp_recognized
      && d_memory;
  rapt_vpu_csr #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN)
  ) u_csr (
      .clock(clock),
      .reset(reset),
      .vector_enabled(idle_cfg_fast ? vector_enabled : enabled_q),
      .retire_cfg_valid,
      .retire_cfg,
      .cfg_valid(idle_cfg_fast || (state == DECODE && d_config)),
      .cfg_vtype(cfg_type),
      .cfg_avl(cfg_avl),
      .cfg_avl_max(cfg_max),
      .cfg_keep_vl(cfg_keep),
      .cfg_illegal(unused_cfg_illegal),
      .cfg_result(cfg_result),
      .csr_valid(state == CSR || decode_csr_exec),
      .csr_addr(command_q.insn[31:20]),
      .csr_write(csr_write),
      .csr_wdata(csr_wdata),
      .csr_rdata(csr_rdata),
      .csr_illegal(csr_illegal),
      .exec_valid(state == FINISH || row_decode_zero || row_fill_done || row_write_done
          || row_mul_write_done || resize_done || fold_done || fp_stream_done
          || (row_scan_decode && !scan_illegal && vl == 0)
          || (state == ROW_SCAN_RSP && (&bank_rsp_valid))
          || (state == MEMORY_RUN && m_done && m_update)
          || (state == REDUCE_RUN && r_done && !r_trap)
          || (state == FR_RUN && fr_done && !fr_trap)
          || (state == MOVE_RUN && c_done && !c_trap)
          || (state == SCAN_RUN && s_done && !s_trap)),
      .exec_fault(state == MEMORY_RUN && m_trap),
      .exec_fof(state == MEMORY_RUN && m_fof),
      .exec_vstart(m_vstart),
      .exec_vl(m_vl),
      .exec_saturated((state == FINISH || resize_done || row_write_done || row_mul_write_done)
          && (saturated_q || row_sat)),
      .vtype(vtype),
      .vl(vl),
      .vstart(vstart),
      .vxrm(vxrm),
      .vxsat(vxsat),
      .dirty(csr_dirty)
  );
  assign arch_cfg = {vtype[XLEN-1], vtype[7:0], vl[$clog2(VLEN):0]};
  assign sub_vtype = {{(XLEN - 8) {vtype[XLEN-1]}}, vtype[7:0]} | vtype;

  wire [20:0] elem_dec_flags = {d_narrow, d_widen, d_fixed, d_fraction, d_carry, d_muldiv, d_mac,
      d_mask_result, d_mask_logic, d_mask_prefix, d_iota, d_compress, d_slide, d_gather,
      d_gather16, d_src_vector, d_extend, d_element_index, d_a_signed, d_b_signed, fp_recognized};
  wire [31:0] elem_state_oh = {idle_memory_start, decode_memory_start, state == MEMORY_RUN,
      state == MEMORY_START, state == REDUCE_RUN, state == REDUCE_START, state == MOVE_RUN,
      state == MOVE_START, state == SCAN_RUN, state == SCAN_START, state == MASK_WRITE_RUN,
      state == MASK_WRITE_START, state == MULDIV_RUN, state == MULDIV_START, state == FP_PIPE_WB,
      state == FT_RSP, state == FT_REQ, state == SCALAR_RSP, state == SCALAR_REQ,
      state == WRITE_RSP, state == WRITE_REQ, state == FILL_WORD, state == OLD_RSP,
      state == OLD_REQ, state == B_RSP, state == B_REQ, state == A_RSP, state == A_REQ,
      state == MASK_RSP, state == MASK_REQ, state == NEXT_ELEMENT, state == IDLE};
  logic [66:0] host_rsp;
  logic [XLEN+TagBits+IndexBits+73:0] mem_req_out;
  logic [3*Banks+Banks*RowBits+Banks*BankBits+Banks*(BankBits/8)-1:0] elem_bank_req;
  logic [31:0] elem_ctrl_out;
  logic [5*XLEN+2*RowBits+$clog2(VLEN)+463:0] elem_data_out;
  assign {host_ready, host_pending, host_rsp_valid, host_rdata} = host_rsp;
  assign {mem_valid, mem_write, mem_probe, mem_addr, mem_size, mem_wdata, mem_tag, mem_index,
          mem_field, mem_rsp_ready, mem_response_dropped} = mem_req_out;
  assign {bank_valid, bank_write, bank_row, bank_wdata, bank_be, bank_rsp_ready} = elem_bank_req;
  assign {elem_valid, elem_write, elem_rsp_valid, elem_rsp_ready, mask_cache_hit,
          mask_event, mask_value, fixed_saturated, slide_write, slide_read, slide_scalar, md_ready,
          md_valid, mw_ready, mw_done, s_ready, s_done, s_trap, c_ready, c_done, c_trap,
          c_row_access, c_row_write, c_row_rd_valid, r_ready, r_done, r_trap, m_ready, m_done,
          m_trap, m_update, m_fof} = elem_ctrl_out;
  assign {elem_rdata, live_mask_byte, cached_predicate, md_result, md_addend, a_input, b_input,
          scalar_b, b_init, scalar_rd_val, s_value, c_copy_row, c_copy_rd_row, m_cause, m_tval,
          m_vl, m_vstart} = elem_data_out;
  rapt_vpu_elem_subsys #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .TagBits(TagBits),
      .BankBits(BankBits),
      .Banks(Banks),
      .CachePredicate(CachePredicate),
      .PackLogic(PackLogic),
      .Zvbb(Zvbb),
      .Zvkt(Zvkt),
      .MisalignedMemory(MisalignedMemory),
      .AddrBits(AddrBits)
  ) u_elem_subsys (
      .clock(clock),
      .reset(reset),
      .elem_owner_in({owner_ready, owner_busy, engine_valid, engine_ready, tag_q}),
      .elem_cmd_in({command_q.insn, engine_command.insn, command_q.rs1, command_q.rs2, d_fixed_op,
          d_alu_op}),
      .elem_dec_flags(elem_dec_flags),
      .elem_csr_in({vtype[XLEN-1], vtype[4:3], sub_vtype, vl, vstart, vxrm, element_vlmax}),
      .elem_exec_in({sew_q, a_size_q, d_size_q, index_q, iota_count_q, a_q, b_q, old_q, md_result_q,
          fp_result_q, mask_q, prefix_seen_q, packed_q}),
      .elem_packed_in({packed_mask_data, packed_result, packed_byte_enable}),
      .elem_fp_in({fp_wb_count_q, fp_pipe_op, selected_fp_valid, ft_recognized, fr_active}),
      .fp_elem_links(fp_elem_links),
      .md_simd_req(md_simd_req),
      .elem_state_oh(elem_state_oh),
      .host_req({host_valid, host_write, host_addr, host_size, host_wdata, host_rsp_ready}),
      .host_rsp(host_rsp),
      .mem_req_out(mem_req_out),
      .mem_ready(mem_ready),
      .mem_rsp({mem_rsp_valid, mem_rsp_tag, mem_rsp_index, mem_rsp_field, mem_rsp_probe, mem_rdata,
          mem_fault, mem_non_idempotent, mem_cause, mem_tval}),
      .elem_bank_req(elem_bank_req),
      .elem_bank_fb({bank_ready, bank_rsp_valid, bank_rdata}),
      .elem_ready(elem_ready),
      .elem_ctrl_out(elem_ctrl_out),
      .elem_row_links(elem_row_links),
      .elem_data_out(elem_data_out)
  );

  rapt_vpu_vrf #(
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks)
  ) u_vrf (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .rd_valid(vrf_rd_valid),
      .rd_ready(bank_rd_ready),
      .rd_row(vrf_rd_row),
      .rsp_valid(bank_rsp_valid),
      .rsp_ready(vrf_rsp_ready),
      .rsp_rdata(bank_rdata),
      .wr_valid(vrf_wr_valid),
      .wr_ready(bank_wr_ready),
      .wr_row(vrf_wr_row),
      .wr_wdata(vrf_wr_wdata),
      .wr_be(vrf_wr_be)
  );

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= IDLE;
      instruction_q <= '0;
      result_q <= '0;
      index_q <= '0;
      sew_q <= '0;
      a_size_q <= 0;
      d_size_q <= 0;
      a_q <= '0;
      row_a_hi_q <= '0;
      b_q <= '0;
      row_b_hi_q <= '0;
      row_old_hi_q <= '0;
      md_result_q <= 0;
      old_q <= 0;
      fp_result_q <= 0;
      fp_element_flags <= 0;
      saturated_q <= 0;
      mask_q <= 1;
      prefix_seen_q <= 0;
      iota_count_q <= 0;
      enabled_q <= 0;
      packed_q <= 0;
      packed_predicate_q <= '0;
    end else begin
      case (state)
        IDLE:
        if (engine_valid && engine_ready) begin
          instruction_q <= engine_command.insn;
          packed_q <= 0;
          enabled_q <= vector_enabled;
          result_q <= '0;
          saturated_q <= 0;
          prefix_seen_q <= 0;
          iota_count_q <= 0;
          if (idle_memory_start && m_ready) state <= MEMORY_RUN;
          else if (idle_cfg_fast) begin
            result_q.rd <= engine_command.insn[11:7];
            result_q.value <= cfg_result;
            result_q.dirty <= csr_dirty;
            state <= COMPLETE;
          end else begin
            state <= DECODE;
          end
        end
        DECODE: begin
          if (!enabled_q || (d_illegal && !fp_recognized) || (fp_recognized && !fp_legal)) begin
            result_q.trap <= 1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
            state <= COMPLETE;
          end else if (d_config) begin
            result_q.rd <= command_q.insn[11:7];
            result_q.value <= cfg_result;
            result_q.dirty <= csr_dirty;
            state <= COMPLETE;
          end else if (d_csr) begin
            result_q.rd <= csr_illegal ? 5'd0 : command_q.insn[11:7];
            result_q.value <= csr_illegal ? '0 : csr_rdata;
            result_q.dirty <= csr_dirty;
            if (csr_illegal) begin
              result_q.trap <= 1;
              result_q.cause <= XLEN'(2);
              result_q.tval <= XLEN'(command_q.insn);
            end
            state <= COMPLETE;
          end else if (ft_scalar) begin
            index_q <= 0;
            sew_q <= vtype[4:3];
            d_size_q <= vtype[4:3];
            mask_q <= 1;
            state <= FT_ROUTE;
          end else if (fr_recognized) state <= FR_START;
          else if (fp_stream_start) begin
            sew_q <= vtype[4:3];
            d_size_q <= vtype[4:3];
            state <= FP_STREAM;
          end else if (row_simd_op) begin
            if (vtype[XLEN-1] || bad_group) begin
              result_q.trap <= 1;
              result_q.cause <= XLEN'(2);
              result_q.tval <= XLEN'(command_q.insn);
              state <= COMPLETE;
            end else if (XLEN'(vstart) >= vl) begin
              result_q.dirty <= csr_dirty;
              result_q.fp_dirty <= fp_recognized;
              state <= COMPLETE;
            end else begin
              index_q <= IndexBits'(vstart) & ~(IndexBits'(15) >> g_d_size);
              sew_q <= g_d_size;
              a_size_q <= g_a_size;
              d_size_q <= g_d_size;
              a_q <= '0;
              row_a_hi_q <= '0;
              b_q <= row_gather_op ? '0 : fp_slide1 ? fp_slide_scalar : b_init;
              row_b_hi_q <= '0;
              row_old_hi_q <= '0;
              mask_q <= 1;
              if (!command_q.insn[25] && !v0_cache_valid_q) state <= ROW_MASK_REQ;
              else if (row_first_read && (&bank_rd_ready)) begin
                if (read_b_first) state <= ROW_A_REQ;
                else if (row_resize_op) state <= ROW_RESIZE;
                else if (row_mul_op)
                  state <= row_single_source ? (d_mac ? ROW_OLD_REQ : ROW_MUL_LO) : ROW_B_REQ;
                else state <= row_single_source ? ROW_WRITE : ROW_B_REQ;
              end else state <= row_begin;
            end
          end else if (d_integer || fp_recognized) state <= CHECK;
          else if (d_memory) state <= m_ready ? MEMORY_RUN : MEMORY_START;
          else if (RowSimd && d_mask_scan) begin
            if (scan_illegal) begin
              result_q.trap <= 1;
              result_q.cause <= XLEN'(2);
              result_q.tval <= XLEN'(command_q.insn);
              state <= COMPLETE;
            end else if (vl == 0) begin
              result_q.rd <= command_q.insn[11:7];
              result_q.value <= command_q.insn[15] && command_q.insn[11:7] != 0 ? '1 : '0;
              result_q.dirty <= csr_dirty;
              state <= COMPLETE;
            end else if (&bank_rd_ready) begin
              state <= scan_read_v0 ? ROW_MASK_RSP : ROW_SCAN_RSP;
            end
          end else if (d_mask_scan) state <= SCAN_START;
          else if (d_scalar_move) state <= SCALAR_CHECK;
          else if (d_move) state <= MOVE_START;
          else if (d_reduce) state <= REDUCE_START;
        end
        CSR: begin
          result_q.rd <= command_q.insn[11:7];
          result_q.value <= csr_rdata;
          result_q.dirty <= csr_dirty;
          if (csr_illegal) begin
            result_q.rd <= 0;
            result_q.value <= 0;
            result_q.trap <= 1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
          end
          state <= COMPLETE;
        end
        SCALAR_CHECK: begin
          sew_q <= vtype[4:3];
          if (vtype[XLEN-1]) begin
            result_q.trap <= 1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
            state <= COMPLETE;
          end else if (command_q.insn[14] && (vstart != 0 || vl == 0)) state <= FINISH;
          else state <= SCALAR_REQ;
        end
        SCALAR_REQ: if (elem_valid && elem_ready) state <= SCALAR_RSP;
        SCALAR_RSP:
        if (elem_rsp_valid && elem_rsp_ready) begin
          if (!command_q.insn[14]) begin
            result_q.rd <= command_q.insn[11:7];
            result_q.value <= command_q.insn[11:7] == 0 ? '0 : scalar_rd_val;
          end
          state <= FINISH;
        end
        CHECK: begin
          if (vtype[XLEN-1] || bad_group) begin
            result_q.trap <= 1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
            state <= COMPLETE;
          end else begin
            packed_q <= word_simd_op;
            if (word_simd_op && XLEN'(vstart) < vl)
              index_q <= IndexBits'(vstart) & ~(IndexBits'(7) >> vtype[4:3]);
            else index_q <= IndexBits'(vstart);
            sew_q <= vtype[4:3];
            a_size_q <= g_a_size;
            d_size_q <= g_d_size;
            a_q <= 0;
            b_q <= b_init;
            mask_q <= 1;
            state <= NEXT_ELEMENT;
          end
        end
        NEXT_ELEMENT: begin
          if (fp_pipe_op && selected_fp_valid) begin
            fp_result_q <= selected_fp_result;
            result_q.fflags <= result_q.fflags | selected_fp_flags;
            state <= FP_PIPE_WB;
          end else if (XLEN'(index_q) >= vl) begin
            if (!fp_pipe_op || fp_wb_count_q == 3'd0) state <= FINISH;
          end else if (fp_pipe_op && fp_wb_count_q == 3'd4) begin
            // Wait for an in-flight pipelined FP result to drain.
          end else if (d_compress || !command_q.insn[25]) begin
            if (!mask_cache_hit || command_q.insn[11:7] == 0) state <= MASK_REQ;
          end else if (packed_q && d_alu_op == 6'h17 && !d_src_vector) state <= FILL_WORD;
          else if (ft_recognized) state <= FT_ROUTE;
          else if (d_gather) state <= d_src_vector ? B_REQ : GATHER_ROUTE;
          else if (d_slide) state <= SLIDE_ROUTE;
          else if (d_vs2) state <= A_REQ;
          else state <= d_src_vector ? B_REQ : execute_state;
        end
        MASK_REQ: if (elem_valid && elem_ready) state <= MASK_RSP;
        MASK_RSP: ;
        GATHER_ROUTE: begin
          if (gather_in_range) state <= A_REQ;
          else begin
            a_q   <= 0;
            state <= WRITE_REQ;
          end
        end
        SLIDE_ROUTE: begin
          if (!slide_write) begin
            index_q <= index_q + 1'b1;
            state   <= NEXT_ELEMENT;
          end else if (slide_read) state <= A_REQ;
          else begin
            a_q   <= slide_scalar ? scalar_b : 64'b0;
            state <= WRITE_REQ;
          end
        end
        A_REQ: if (elem_valid && elem_ready) state <= A_RSP;
        A_RSP:
        if (elem_rsp_valid) begin
          a_q <= a_input;
          if (row_gather_op) begin
            b_q <= elem_rdata;
            state <= ROW_FILL;
          end else if (d_gather) state <= WRITE_REQ;
          else if (OptimizeOperandReads && d_src_vector && a_size_q == sew_q
              && command_q.insn[24:20] == command_q.insn[19:15]) begin
            b_q <= b_input;
            state <= execute_state;
          end else if (!packed_q && merge_skip_reads && !mask_q) state <= execute_state;
          else state <= d_src_vector ? B_REQ : execute_state;
        end
        B_REQ: if (elem_valid && elem_ready) state <= B_RSP;
        B_RSP:
        if (elem_rsp_valid) begin
          b_q <= b_input;
          state <= d_gather ? GATHER_ROUTE : execute_state;
        end
        OLD_REQ: if (elem_valid && elem_ready) state <= OLD_RSP;
        OLD_RSP:
        if (elem_rsp_valid) begin
          old_q <= elem_rdata;
          state <= packed_q ? WRITE_REQ : fp_recognized ? FP_START : MULDIV_START;
        end
        FT_ROUTE: begin
          fp_element_flags <= 0;
          if (ft_read_source) state <= FT_REQ;
          else if (ft_write_vector) begin
            fp_result_q <= ft_result;
            state <= WRITE_REQ;
          end else state <= FINISH;
        end
        FT_REQ: if (elem_valid && elem_ready) state <= FT_RSP;
        FT_RSP:
        if (elem_rsp_valid && elem_rsp_ready) begin
          if (ft_write_scalar) begin
            result_q.rd <= command_q.insn[11:7];
            result_q.fp_write <= 1;
            result_q.fp_value <= ft_result;
            state <= FINISH;
          end else begin
            fp_result_q <= ft_result;
            state <= WRITE_REQ;
          end
        end
        FP_STREAM: begin
          if (fp_stream_load) begin
            {row_a_hi_q, a_q} <= fp_row_vs2;
            {row_b_hi_q, b_q} <= fp_row_vs1;
            {row_old_hi_q, old_q} <= fp_row_vd;
          end
          if (fp_stream_ready && fp_stream_rsp_valid)
            result_q.fflags <= result_q.fflags | fp_stream_rsp_flags;
          if (fp_stream_done) begin
            result_q.dirty <= csr_dirty;
            result_q.fp_dirty <= 1'b1;
            state <= COMPLETE;
          end
        end
        FP_START:
        if (fp_misc) begin
          fp_result_q <= fp_misc_result_sel;
          fp_element_flags <= fp_misc_flags_sel;
          state <= fp_mask_result ? MASK_WRITE_START : WRITE_REQ;
        end else if (selected_fp_ready) begin
          if (fp_pipe_op) begin
            index_q <= index_q + 1'b1;
            if (!selected_fp_valid && fp_wb_count_q < 3'd3
                && XLEN'(index_q + 1'b1) < vl && command_q.insn[25])
              state <= A_REQ;
            else state <= NEXT_ELEMENT;
          end else state <= FP_RUN;
        end
        FP_RUN:
        if (selected_fp_valid) begin
          fp_result_q <= selected_fp_result;
          fp_element_flags <= selected_fp_flags;
          state <= WRITE_REQ;
        end
        FP_PIPE_WB: if (elem_valid && elem_ready) state <= NEXT_ELEMENT;
        MULDIV_START: if (md_ready) state <= MULDIV_RUN;
        MULDIV_RUN:
        if (md_valid) begin
          md_result_q <= d_mac ? (!d_widen && command_q.insn[27] ? md_addend - md_result
              : md_addend + md_result) : md_result;
          state <= WRITE_REQ;
        end
        MASK_WRITE_START: if (mw_ready) state <= MASK_WRITE_RUN;
        MASK_WRITE_RUN:
        if (mw_done) begin
          if (fp_recognized) result_q.fflags <= result_q.fflags | fp_element_flags;
          if (d_mask_prefix) prefix_seen_q <= prefix_seen_q || a_q[0];
          index_q <= index_q + 1'b1;
          state   <= NEXT_ELEMENT;
        end
        // vmv.v.x/i has no VRF input. Replace each acknowledged write with
        // the next word, retaining the range mask for restart and tail bytes.
        FILL_WORD:
        if (elem_ready) begin
          if (XLEN'(next_word) >= vl) state <= WRITE_RSP;
          else index_q <= next_word;
        end
        WRITE_REQ:
        if (elem_valid && elem_ready) begin
          if (d_fixed) saturated_q <= saturated_q || fixed_saturated;
          state <= WRITE_RSP;
        end
        WRITE_RSP:
        if (elem_rsp_valid) begin
          if (fp_recognized) result_q.fflags <= result_q.fflags | fp_element_flags;
          if (d_iota || d_compress)
            iota_count_q <= iota_count_q + (d_compress ? IndexBits'(1) : IndexBits'(a_q[0]));
          index_q <= index_q + (packed_q ? IndexBits'(packed_count) : IndexBits'(1));
          state <= ft_scalar ? FINISH : NEXT_ELEMENT;
        end
        FINISH: begin
          result_q.dirty <= csr_dirty;
          result_q.fp_dirty <= fp_recognized;
          state <= COMPLETE;
        end
        SCAN_START: if (s_ready) state <= SCAN_RUN;
        SCAN_RUN:
        if (s_done) begin
          result_q.trap <= s_trap;
          result_q.cause <= s_trap ? XLEN'(2) : '0;
          result_q.tval <= s_trap ? XLEN'(command_q.insn) : '0;
          result_q.rd <= s_trap ? 5'b0 : command_q.insn[11:7];
          result_q.value <= s_trap || command_q.insn[11:7] == 0 ? '0 : s_value;
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end
        MOVE_START: if (c_ready) state <= MOVE_RUN;
        MOVE_RUN:
        if (c_done) begin
          result_q.trap <= c_trap;
          result_q.cause <= c_trap ? XLEN'(2) : '0;
          result_q.tval <= c_trap ? XLEN'(command_q.insn) : '0;
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end
        FR_START: if (fr_ready) state <= FR_RUN;
        FR_RUN:
        if (fr_done) begin
          result_q.trap <= fr_trap;
          result_q.cause <= fr_trap ? XLEN'(2) : '0;
          result_q.tval <= fr_trap ? XLEN'(command_q.insn) : '0;
          result_q.dirty <= csr_dirty;
          result_q.fflags <= fr_flags;
          result_q.fp_dirty <= !fr_trap;
          state <= COMPLETE;
        end
        REDUCE_START: if (r_ready) state <= REDUCE_RUN;
        REDUCE_RUN:
        if (r_done) begin
          result_q.trap <= r_trap;
          result_q.cause <= r_trap ? XLEN'(2) : '0;
          result_q.tval <= r_trap ? XLEN'(command_q.insn) : '0;
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end
        MEMORY_START: if (m_ready) state <= MEMORY_RUN;
        MEMORY_RUN:
        if (m_done) begin
          result_q.trap <= m_trap;
          result_q.cause <= m_cause;
          result_q.tval <= m_tval;
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end
        ROW_MASK_REQ: if (&bank_rd_ready) state <= ROW_MASK_RSP;
        ROW_MASK_RSP: if (&bank_rsp_valid) state <= d_mask_scan ? ROW_SCAN_RSP : row_begin;
        ROW_SCAN_RSP:
        if (&bank_rsp_valid) begin
          result_q.rd <= command_q.insn[11:7];
          result_q.value <= command_q.insn[11:7] == 0 ? '0
              : row_scan_missing ? '1 : XLEN'(row_scan_value);
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end
        ROW_CMP_OLD_REQ: if (&bank_rd_ready) state <= ROW_A_REQ;
        ROW_FILL:
        if (&bank_wr_ready) begin
          if (XLEN'(next_row_index) >= vl) begin
            result_q.dirty <= csr_dirty;
            state <= COMPLETE;
          end else begin
            index_q <= next_row_index;
          end
        end
        ROW_A_REQ:
        if (&bank_rd_ready) begin
          if (cmp_read_old) old_q[15:0] <= bank_pairs[index_q[6:4]];
          if (slide_pair) state <= ROW_SLIDE_NEXT;
          else if (row_reduce_op) begin
            for (int i = 0; i < 8; i++) begin
              a_q[i*8+:8] <= !seed_once || seed_be[i] ? seed_word[i*8+:8] : '0;
            end
            row_a_hi_q <= seed_once ? '0 : seed_word;
            state <= ROW_REDUCE;
          end else if (row_resize_op) begin
            if (d_src_vector) row_b_hi_q <= resize_b_hi_sel ? bank_hi64 : bank_lo64;
            state <= ROW_RESIZE;
          end else if (row_mul_op) begin
            state <= row_single_source ? (d_mac ? ROW_OLD_REQ : ROW_MUL_LO) : ROW_B_REQ;
          end else begin
            state <= row_single_source ? ROW_WRITE : ROW_B_REQ;
          end
        end
        ROW_B_REQ:
        if (row_b_ready && (&bank_rd_ready)) begin
          if (d_vs2 && !row_mul_op && !read_b_first) begin
            a_q <= bank_lo64;
            row_a_hi_q <= bank_hi64;
          end
          if (read_b_first) state <= ROW_A_REQ;
          else if (row_mul_op) state <= d_mac ? ROW_OLD_REQ : ROW_MUL_LO;
          else state <= ROW_WRITE;
        end
        ROW_OLD_REQ: if ((&bank_rsp_valid) && (&bank_rd_ready)) state <= ROW_MUL_LO;
        ROW_SLIDE_NEXT:
        if ((&bank_rsp_valid) && (&bank_rd_ready)) begin
          {row_a_hi_q, a_q} <= {bank_hi64, bank_lo64};
          state <= ROW_WRITE;
        end
        ROW_WRITE:
        if ((&bank_rsp_valid) && (&bank_wr_ready)) begin
          if (slide_pair) {row_a_hi_q, a_q} <= {bank_hi64, bank_lo64};
          if (!row_more) begin
            result_q.dirty <= csr_dirty;
            result_q.fp_dirty <= fp_recognized;
            state <= COMPLETE;
          end else begin
            index_q <= next_row_index;
            if (!cmp_read_old && (&bank_rd_ready))
              state <= row_single_source ? ROW_WRITE : ROW_B_REQ;
            else state <= row_begin;
          end
        end
        ROW_MUL_LO: if (&bank_rsp_valid) state <= ROW_MUL_HI;
        ROW_MUL_HI: begin
          if (!row_more) state <= ROW_MUL_DRAIN;
          else if (three_reads) state <= ROW_MUL_OLD;
          else begin
            index_q <= next_row_index;
            state <= ROW_MUL_LO;
          end
        end
        ROW_MUL_OLD:
        if (&bank_rsp_valid) begin
          index_q <= next_row_index;
          state <= ROW_MUL_LO;
        end
        ROW_MUL_DRAIN: ;
        ROW_REDUCE:
        if (&bank_rsp_valid) begin
          for (int i = 0; i < 8; i++) begin
            if (packed_byte_enable[i]) a_q[i*8+:8] <= packed_result[i*8+:8];
            if (packed_byte_enable_hi[i]) row_a_hi_q[i*8+:8] <= packed_result_hi[i*8+:8];
          end
          if (row_more) index_q <= next_row_index;
          else state <= ROW_FOLD;
        end
        ROW_FOLD: begin
          if (fold_done) begin
            result_q.dirty <= csr_dirty;
            state <= COMPLETE;
          end else begin
            a_q <= packed_result;
          end
        end
        ROW_RESIZE:
        if (resize_fire) begin
          if (need_high || row_more) begin
            if (!need_high) index_q <= next_row_index;
            if (&bank_rd_ready) state <= d_src_vector ? ROW_A_REQ : ROW_RESIZE;
            else state <= row_begin;
          end else begin
            result_q.dirty <= csr_dirty;
            state <= COMPLETE;
          end
        end
        COMPLETE: if (result_ready) state <= IDLE;
        default: state <= IDLE;
      endcase
      if (row_sat) saturated_q <= 1'b1;
      if (row_mul_write_done) begin
        result_q.dirty <= csr_dirty;
        state <= COMPLETE;
      end
      // Reuse the prologue operand registers as soon as HI has sampled them.
      if ((&bank_rsp_valid) && row_mul_op) begin
        if (state == ROW_B_REQ || (state == ROW_OLD_REQ && row_single_source)
            || state == ROW_MUL_HI) begin
          a_q <= mul_src_lo;
          row_a_hi_q <= mul_src_hi;
        end
        if (d_src_vector && (state == ROW_OLD_REQ || state == ROW_MUL_OLD
            || (state == ROW_MUL_HI && d_mac && row_single_source))) begin
          b_q <= mul_src_lo;
          row_b_hi_q <= mul_src_hi;
        end
        if (mul_low_issue) begin
          if (d_mac) row_old_hi_q <= bank_hi64;
          else begin
            if (row_single_source) row_a_hi_q <= mul_src_hi;
            if (d_src_vector) row_b_hi_q <= mul_src_hi;
          end
        end
      end
      // A freshly returned byte and a cached byte use exactly the same
      // predicate routing, including carry/merge and inactive elements.
      if (mask_event) begin
        mask_q <= mask_value;
        if (packed_q) begin
          packed_predicate_q <= (state == MASK_RSP ? live_mask_byte : cached_predicate)
              >> index_q[2:0];
          state <= d_vs2 ? A_REQ : (d_src_vector ? B_REQ : execute_state);
        end else if (!mask_value && !d_merge && !d_carry
            && !(ft_recognized && ft_operation == 0)) begin
          index_q <= index_q + 1'b1;
          state <= NEXT_ELEMENT;
        end else if (ft_recognized) state <= FT_ROUTE;
        else if (merge_skip_reads && mask_value) state <= d_src_vector ? B_REQ : execute_state;
        else
          state <= d_gather ? (d_src_vector ? B_REQ : GATHER_ROUTE) : d_slide
              ? SLIDE_ROUTE : d_vs2 ? A_REQ : (d_src_vector ? B_REQ : execute_state);
      end
    end
  end
  `RAPT_SVA(clock, reset, VPU_NO_DROPPED_INTERNAL_RESULT, !dropped)
  `RAPT_SVA_NEXT(clock, reset, VPU_COMMAND_HELD_WHILE_EXECUTING, state != IDLE, $stable({command_q,
                                                                                         tag_q}))
  `RAPT_SVA_IMPLY(clock, reset, VPU_EXCLUDES_HOST, owner_busy, !host_ready && !host_rsp_valid)
  // Consequent extracted so the SVA macro argument stays short and the
  // formatter cannot rejoin it past the column limit.
  logic vpu_writes_authorized;
  assign vpu_writes_authorized = state == WRITE_REQ || state == FILL_WORD || state == FP_PIPE_WB
      || state == MEMORY_RUN || state == MASK_WRITE_RUN || state == REDUCE_RUN || state == FR_RUN
      || state == MOVE_RUN || state == SCALAR_REQ;
  `RAPT_SVA_IMPLY(clock, reset, VPU_WRITES_AUTHORIZED,
                  elem_valid && elem_ready && elem_write && owner_busy, vpu_writes_authorized)
  `RAPT_SVA_IMPLY(clock, reset, VPU_MOVE_ROW_OWNED, c_row_access,
                  state == MOVE_RUN && owner_busy && (&bank_rd_ready) && (&bank_wr_ready))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MOVE_ROW_DATA, c_row_access && c_row_write, &bank_rsp_valid)
  `RAPT_SVA_IMPLY(clock, reset, VPU_SIMD_ROW_OWNED, row_vrf_access || fp_stream_active,
                  owner_busy && !c_row_access && !elem_valid)
`ifdef RAPT_SVA_ACTIVE
  `RAPT_SVA(clock, reset, VPU_HOST_READY_EQUIVALENT,
            host_ready == (!owner_busy && !host_pending && elem_ready))
`endif
  `RAPT_SVA_IMPLY(clock, reset, VPU_MEMORY_AUTHORIZED, mem_valid, owner_busy && state == MEMORY_RUN)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FPR_COMPLETION_KIND, rsp_valid && rsp_fp_write,
                  !rsp_trap && rsp_fp_dirty && rsp_result == 0)
endmodule
