`include "rapt_sva.svh"

// Vector Arithmetic / General Execution Pipeline (VALU).
// Decodes and executes non-memory vector operations (Row-SIMD, FP cluster,
// elementwise integer/fixed/muldiv/slide/gather/mask/move/reduce, vset/CSR)
// and mediates idle-only host VRF access.
module rapt_vpu_valu #(
    parameter bit ScalarFpAtHead = 0,
    parameter bit DualPipe = 0,
    parameter int TagBits = 10,
    parameter int MetadataBits = 64,
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit OptimizeOperandReads = 1,
    parameter bit CachePredicate = 1,
    parameter bit ShareIntFpConverters = 1,
    parameter bit PackLogic = 1,
    parameter bit RowGather = 1,
    parameter bit Zvbb = 0,
    parameter bit Zvfhmin = 0,
    parameter bit Zvkt = 0,
    parameter int AddrBits = $clog2(32 * VLEN / 8),
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int StartBits = $clog2(VLEN),
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks),
    parameter int ResultBits = 1 + XLEN + XLEN + 5 + XLEN + 1 + 5 + 1 + 1 + 64
) (
    input  logic                              clock,
    input  logic                              reset,
    input  logic                              kill_valid,
    input  logic                              fp_pending,
    input  logic                              fp_cancel,
    input  logic                              viq_busy,
    input  logic                              vlsu_busy,
    input  logic                              retire_cfg_valid,
    // Live FP scalar operands (ScalarFpAtHead single-entry compatibility)
    input  logic [63:0]                       live_frs1,
    input  logic [2:0]                        live_frm,
    input  logic                              live_fp_enabled,
    // Issue interface from VIQ
    input  logic                              issue_valid,
    output logic                              issue_ready,
    input  logic [TagBits-1:0]                issue_tag,
    input  logic [MetadataBits-1:0]           issue_metadata,
    input  logic [31:0]                       issue_insn,
    input  logic [XLEN-1:0]                   issue_rs1,
    input  logic [XLEN-1:0]                   issue_rs2,
    input  logic [63:0]                       issue_frs1,
    input  logic [2:0]                        issue_frm,
    input  logic                              issue_fp_enabled,
    input  logic                              issue_fast_committed,
    input  logic                              issue_snap_enabled,
    input  logic                              issue_snap_vill,
    input  logic [7:0]                        issue_snap_vtype_low,
    input  logic [IndexBits-1:0]              issue_snap_vl,
    input  logic [StartBits-1:0]              issue_snap_vstart,
    input  logic [1:0]                        issue_snap_vxrm,
    input  logic                              issue_changes_csr,
    // Status & response to VIQ
    output logic                              active,
    output logic                              changes_csr,
    output logic                              fast_fixed_active,
    output logic                              fast_fixed_done,
    output logic [TagBits-1:0]                active_tag,
    output logic                              done_now,
    output logic                              rsp_valid,
    input  logic                              rsp_ready,
    output logic [TagBits-1:0]                rsp_tag,
    output logic [MetadataBits-1:0]           rsp_metadata,
    output logic [ResultBits-1:0]             rsp_payload,
    // CSR interface to shared rapt_vpu_csr
    output logic                              csr_enabled,
    output logic                              cfg_valid,
    output logic [XLEN-1:0]                   cfg_vtype,
    output logic [XLEN-1:0]                   cfg_avl,
    output logic                              cfg_avl_max,
    output logic                              cfg_keep_vl,
    input  logic [XLEN-1:0]                   cfg_result,
    output logic                              csr_valid,
    output logic [11:0]                       csr_addr,
    output logic                              csr_write,
    output logic [XLEN-1:0]                   csr_wdata,
    input  logic [XLEN-1:0]                   csr_rdata,
    input  logic                              csr_illegal,
    output logic                              exec_csr,
    output logic                              exec_saturated,
    output logic                              csr_busy_o,
    input  logic                              csr_dirty,
    // Scoreboard hooks
    output logic [4:0]                        sb_rd_reg,
    output logic [4:0]                        sb_wr_reg,
    input  logic                              sb_rd_blocked,
    input  logic                              sb_wr_blocked,
    input  logic                              sb_vlsu_older,
    output logic                              row_wr_done,
    output logic [4:0]                        row_wr_reg,
    // VRF arbiter port
    output logic                              vrf_urgent,
    output logic                              vrf_rsp_needs_wr,
    output logic                              vrf_rsp_needs_rd,
    output logic [Banks-1:0]                  vrf_rd_valid,
    input  logic [Banks-1:0]                  vrf_rd_ready,
    output logic [Banks-1:0][RowBits-1:0]     vrf_rd_row,
    input  logic [Banks-1:0]                  vrf_rsp_valid,
    output logic [Banks-1:0]                  vrf_rsp_ready,
    input  logic [Banks-1:0][BankBits-1:0]    vrf_rsp_rdata,
    output logic [Banks-1:0]                  vrf_wr_valid,
    input  logic [Banks-1:0]                  vrf_wr_ready,
    output logic [Banks-1:0][RowBits-1:0]     vrf_wr_row,
    output logic [Banks-1:0][BankBits-1:0]    vrf_wr_wdata,
    output logic [Banks-1:0][BankBits/8-1:0]  vrf_wr_be,
    // Post-arbitration accepted VRF write snoop (for v0 predicate cache coherency)
    input  logic [Banks-1:0]                  vrf_snoop_valid,
    input  logic [Banks-1:0][RowBits-1:0]     vrf_snoop_row,
    input  logic [Banks-1:0][BankBits-1:0]    vrf_snoop_wdata,
    input  logic [Banks-1:0][BankBits/8-1:0]  vrf_snoop_be,
    // Idle-only host VRF access
    input  logic                              host_valid,
    output logic                              host_ready,
    output logic                              host_pending,
    input  logic                              host_write,
    input  logic [AddrBits-1:0]               host_addr,
    input  logic [1:0]                        host_size,
    input  logic [63:0]                       host_wdata,
    output logic                              host_rsp_valid,
    input  logic                              host_rsp_ready,
    output logic [63:0]                       host_rdata
);
  localparam bit RowPort128 = Banks == 2 && BankBits == 64 && VLEN >= 128;
  localparam bit RowSimd = PackLogic && RowPort128 && VLEN == 128;
  localparam int HiBank = Banks > 1 ? 1 : 0;

  typedef struct packed {
    logic [31:0]     insn;
    logic [XLEN-1:0] rs1;
    logic [XLEN-1:0] rs2;
    logic [63:0]     frs1;
    logic [2:0]      frm;
    logic            fp_enabled;
  } command_t;

  typedef struct packed {
    logic            trap;
    logic [XLEN-1:0] cause;
    logic [XLEN-1:0] tval;
    logic [4:0]      rd;
    logic [XLEN-1:0] value;
    logic            dirty;
    logic [4:0]      fflags;
    logic            fp_dirty;
    logic            fp_write;
    logic [63:0]     fp_value;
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
    ROW_SLIDE_NEXT,
    ROW_GATHER_HI,
    ROW_GATHER_EXEC,
    ROW_GATHER_WB
  } state_t;

  state_t state, execute_state;
  command_t valu_cmd_q;
  result_t result_q;
  logic [TagBits-1:0] valu_tag_q;
  logic [MetadataBits-1:0] valu_meta_q;
  logic valu_fast_committed_q, valu_changes_csr_q;
  logic exec_vill_q, enabled_q;
  logic [7:0] exec_vtype_low_q;
  logic [IndexBits-1:0] exec_vl_q;
  logic [StartBits-1:0] exec_vstart_q;
  logic [1:0] exec_vxrm_q;

  wire [XLEN-1:0] exec_vtype = {exec_vill_q, {(XLEN - 9) {1'b0}}, exec_vtype_low_q};
  wire [XLEN-1:0] exec_vl = XLEN'(exec_vl_q);
  wire [StartBits-1:0] exec_vstart = exec_vstart_q;
  wire [1:0] exec_vxrm = exec_vxrm_q;
  wire [XLEN-1:0] sub_vtype = {{(XLEN - 8) {exec_vtype[XLEN-1]}}, exec_vtype[7:0]} | exec_vtype;

  // VALU datapath & decode signals
  logic [IndexBits-1:0] index_q, iota_count_q, element_vlmax;
  logic [1:0] sew_q, a_size_q, d_size_q, g_a_size, g_d_size, d_extend_shift;
  logic [5:0] d_alu_op;
  logic [3:0] d_fixed_op;
  logic [63:0] a_q, b_q, old_q, md_result_q, fp_result_q, row_a_hi_q, row_b_hi_q, row_old_hi_q;
  logic [63:0] a_input, b_input, scalar_b, b_init;
  logic [XLEN-1:0] scalar_rd_val, csr_operand;
  logic [4:0] fp_element_flags;
  logic [7:0] packed_predicate_q, cached_predicate, live_mask_byte;
  logic mask_q, saturated_q, prefix_seen_q, packed_q, merge_skip_reads, geometry_legal;
  /* verilator lint_off UNUSEDSIGNAL */
  logic d_memory, elem_write;
  /* verilator lint_on UNUSEDSIGNAL */
  logic d_config, d_csr, d_integer, d_src_vector, d_vs2, d_merge, d_illegal;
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
  logic three_reads, row_more, need_high, resize_b_hi_sel, mul_step, row_scan_decode;
  logic scan_illegal, scan_read_v0, row_first_read, row_decode_zero, row_fill_done, row_write_done;
  logic row_mul_write_done, resize_fire, resize_done, fold_done, seed_once, row_sat;
  logic v0_cache_valid_q, packed_old, row_scan_missing, row_vrf_access;
  logic row_gather_vv_op, gather_need_hi, gather_more_src, row_gather_wb_done;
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
  logic [63:0] md_result, md_addend, elem_rdata;
  logic [XLEN-1:0] s_value;
  logic [RowBits-1:0] c_copy_row, c_copy_rd_row;
  logic elem_valid, elem_ready, elem_rsp_valid, elem_rsp_ready;
  logic mask_cache_hit, mask_event, mask_value, bad_group;

  logic [Banks-1:0] bank_valid, bank_ready, bank_write, bank_rsp_ready;
  logic [Banks-1:0] bank_rd_ready, bank_wr_ready;
  logic [Banks-1:0][RowBits-1:0] bank_row;
  logic [Banks-1:0][BankBits-1:0] bank_wdata;
  logic [Banks-1:0][BankBits/8-1:0] bank_be;

  logic [AddrBits+3*IndexBits+68:0] fp_elem_links;
  logic [192:0] md_simd_req;
  logic mul_stall;
  logic [136:0] elem_row_links;
  int signed element_lm;
  int unsigned element_capacity;

  assign merge_skip_reads = OptimizeOperandReads && !Zvkt && d_merge;
  assign active = state != IDLE;
  assign changes_csr = (state != IDLE) && valu_changes_csr_q;
  assign active_tag = valu_tag_q;
  assign rsp_valid = (state == COMPLETE) && !valu_fast_committed_q && !fp_pending;
  assign rsp_tag = valu_tag_q;
  assign rsp_metadata = valu_meta_q;
  assign rsp_payload = result_q;

  wire [63:0] active_frs1 = (ScalarFpAtHead && !DualPipe) ? live_frs1 : valu_cmd_q.frs1;
  wire [2:0] active_frm = (ScalarFpAtHead && !DualPipe) ? live_frm : valu_cmd_q.frm;
  wire active_fp_en = (ScalarFpAtHead && !DualPipe) ? live_fp_enabled : valu_cmd_q.fp_enabled;
  wire command_t command_q = {
      valu_cmd_q.insn, valu_cmd_q.rs1, valu_cmd_q.rs2, active_frs1, active_frm, active_fp_en
  };

  /* verilator lint_off UNUSEDSIGNAL */
  wire [7:0][15:0] bank_pairs = 128'(vrf_rsp_rdata);
  wire [63:0] bank_lo64 = 64'(vrf_rsp_rdata[0]);
  wire [63:0] bank_hi64 = 64'(vrf_rsp_rdata[HiBank]);
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- Fast-commit completion & zero-bubble back-to-back Row-SIMD launch ----
  wire valu_fast_finish = valu_fast_committed_q && (
      row_decode_zero || row_fill_done || row_write_done || row_mul_write_done
      || resize_done || fold_done || row_gather_wb_done || state == FINISH
      || (state == MOVE_RUN && c_done && !c_trap)
      || (state == REDUCE_RUN && r_done && !r_trap));
  wire valu_b2b_ready = DualPipe && valu_fast_committed_q && (row_write_done || row_fill_done);
  assign fast_fixed_active = active && valu_fast_committed_q && d_fixed;
  assign fast_fixed_done = fast_fixed_active && valu_fast_finish;
  assign issue_ready = (state == IDLE) || valu_b2b_ready;
  wire launch_fire = issue_valid && issue_ready;
  assign done_now = (state == COMPLETE && rsp_ready) || valu_fast_finish || fp_cancel;

  // Fast Row-SIMD launch directly from VIQ head (skips IDLE -> DECODE -> ROW_A_REQ).
  logic fl_alu_op_ok;
  always_comb begin
    case (issue_insn[31:26])
      6'h00, 6'h02, 6'h03, 6'h04, 6'h05, 6'h06, 6'h07, 6'h09, 6'h0a, 6'h0b,
      6'h17, 6'h25, 6'h28, 6'h29: fl_alu_op_ok = 1'b1;
      default: fl_alu_op_ok = 1'b0;
    endcase
  end
  wire fl_ok = RowSimd && issue_fast_committed && issue_snap_enabled && !issue_snap_vill
      && (issue_snap_vstart == '0) && (issue_snap_vl != '0)
      && (issue_insn[6:0] == 7'h57) && issue_insn[25]
      && (issue_insn[14:12] inside {3'd0, 3'd3, 3'd4}) && fl_alu_op_ok;
  wire fl_is_fill = (issue_insn[31:26] == 6'h17) && (issue_insn[14:12] != 3'd0);
  wire fl_uses_vs2 = (issue_insn[31:26] != 6'h17);
  wire fl_src_vec = (issue_insn[14:12] == 3'd0);
  wire fl_single_src = !fl_uses_vs2 || !fl_src_vec
      || (OptimizeOperandReads && issue_insn[24:20] == issue_insn[19:15]);
  wire [4:0] fl_rd_reg = fl_uses_vs2 ? issue_insn[24:20] : issue_insn[19:15];
  wire fl_rd_intent = launch_fire && fl_ok && !fl_is_fill;
  // Only the host can read while the VIQ is empty. A final row has no
  // prefetch, so the next source can reach the scoreboard before launch.
  wire fl_addr_select = (state == IDLE && viq_busy) || state == ROW_FILL
      || (state == ROW_WRITE && !row_more);
  wire fl_rd_req = fl_rd_intent && (!vlsu_busy || sb_vlsu_older);

  logic [63:0] fl_b_init;
  always_comb begin
    fl_b_init = 64'($signed(issue_rs1));
    if (issue_insn[14:12] == 3'b011) begin
      fl_b_init = 64'($signed(issue_insn[19:15]));
      if (issue_insn[31:26] == 6'h25 || issue_insn[31:26] == 6'h28 || issue_insn[31:26] == 6'h29)
        fl_b_init = 64'(issue_insn[19:15]);
    end
  end

  wire idle_is_config = issue_insn[6:0] == 7'h57 && issue_insn[14:12] == 3'b111
      && (!issue_insn[31] || issue_insn[31:30] == 2'b11 || issue_insn[31:25] == 7'b1000000);
  wire idle_cfg_fast = (state == IDLE) && launch_fire && issue_snap_enabled && idle_is_config;

  // CSR control outputs
  wire decode_csr_exec = state == DECODE && enabled_q && !d_illegal && !fp_recognized && d_csr;
  assign exec_csr = !valu_fast_committed_q && (
      state == FINISH || row_decode_zero || row_fill_done || row_write_done
      || row_mul_write_done || resize_done || fold_done || fp_stream_done
      || row_gather_wb_done
      || (row_scan_decode && !scan_illegal && exec_vl == 0)
      || (state == ROW_SCAN_RSP && (&vrf_rsp_valid))
      || (state == REDUCE_RUN && r_done && !r_trap)
      || (state == FR_RUN && fr_done && !fr_trap)
      || (state == MOVE_RUN && c_done && !c_trap)
      || (state == SCAN_RUN && s_done && !s_trap));
  assign exec_saturated = d_fixed && (state == FINISH || resize_done || row_write_done
      || row_mul_write_done)
      && (saturated_q || row_sat);
  assign csr_enabled = idle_cfg_fast ? issue_snap_enabled : enabled_q;
  assign cfg_valid = idle_cfg_fast || (state == DECODE && d_config);
  assign csr_valid = (state == CSR) || decode_csr_exec;
  assign csr_addr = command_q.insn[31:20];
  // Note: idle_cfg_fast is serial_exec (only launches when vlsu_busy == 0), so
  // omitting it here keeps csr_busy_o independent of launch_fire.
  assign csr_busy_o = retire_cfg_valid || (state == DECODE && d_config)
      || (state == CSR) || decode_csr_exec || exec_csr;

  // VRF request muxing & scoreboard gating
  wire [Banks-1:0] elem_rd_valid = bank_valid & ~bank_write;
  wire [Banks-1:0] elem_wr_valid = bank_valid & bank_write;
  wire [Banks-1:0] valu_raw_rd_valid = fl_rd_req ? {Banks{1'b1}}
      : fp_stream_active ? {Banks{fp_row_rd_valid}}
      : c_row_access ? {Banks{c_row_rd_valid}}
      : row_vrf_access ? row_vrf_rd_valid : elem_rd_valid;
  wire [Banks-1:0][RowBits-1:0] valu_raw_rd_row = fl_addr_select ? {Banks{RowBits'(fl_rd_reg)}}
      : fp_stream_active ? {Banks{fp_row_rd_addr}}
      : c_row_access ? {Banks{c_copy_rd_row}}
      : row_vrf_access ? row_vrf_rd_row : bank_row;
  wire [Banks-1:0] valu_raw_rsp_ready = fp_stream_active ? '1
      : c_row_access ? {Banks{c_row_write}}
      : row_vrf_access ? row_vrf_rsp_ready : bank_rsp_ready;
  wire [Banks-1:0] valu_raw_wr_valid = fp_stream_active ? {Banks{fp_row_wr_valid}}
      : c_row_access ? {Banks{c_row_write}}
      : row_vrf_access ? row_vrf_wr_valid : elem_wr_valid;
  wire [Banks-1:0][RowBits-1:0] valu_raw_wr_row = fp_stream_active ? {Banks{fp_row_wr_addr}}
      : c_row_access ? {Banks{c_copy_row}}
      : row_vrf_access ? row_vrf_wr_row : bank_row;
  assign vrf_wr_wdata = fp_stream_active ? fp_row_wdata
      : c_row_access ? vrf_rsp_rdata
      : row_vrf_access ? row_vrf_wdata : bank_wdata;
  assign vrf_wr_be = fp_stream_active ? fp_row_be
      : c_row_access ? '1
      : row_vrf_access ? row_vrf_be : bank_be;

  // Hold pending VRF read responses whenever the scoreboard blocks the read or
  // write that gates this state's transition; otherwise vrf_arb would consume
  // and drop the response while VALU waits forever for &vrf_rsp_valid.
  // FP_STREAM captures each accepted synchronous response independently
  // of its next read and write. Holding it on a younger blocked request
  // would deliver a stale row again on the next cycle.
  wire sb_blocks_wr_state = !fp_stream_active && sb_wr_blocked
      && ((|valu_raw_wr_valid) || state == ROW_WRITE || state == ROW_RESIZE);
  wire sb_blocks_rd_state = !fp_stream_active && sb_rd_blocked && (|valu_raw_rd_valid)
      && !(state == ROW_WRITE || state == ROW_RESIZE);
  wire sb_rsp_hold = sb_blocks_wr_state || sb_blocks_rd_state;
  assign vrf_rsp_ready = sb_rsp_hold ? '0 : valu_raw_rsp_ready;
  assign vrf_rsp_needs_wr = (state == ROW_WRITE) || (state == ROW_RESIZE);
  assign vrf_rsp_needs_rd = (state == ROW_B_REQ) || (state == ROW_A_REQ)
      || (state == ROW_OLD_REQ) || (state == ROW_SLIDE_NEXT)
      || (state == ROW_MUL_LO) || (state == ROW_MUL_HI) || (state == ROW_MUL_OLD)
      || (state == ROW_GATHER_HI) || (state == ROW_GATHER_EXEC && (gather_more_src || row_more))
      || (state == ROW_GATHER_WB && row_more)
      || (state == ROW_MASK_RSP && d_mask_scan);

  assign sb_rd_reg = valu_raw_rd_row[0][RowBits-1:RowBits-5];
  assign sb_wr_reg = valu_raw_wr_row[0][RowBits-1:RowBits-5];
  assign vrf_rd_row = valu_raw_rd_row;
  assign vrf_wr_row = valu_raw_wr_row;
  assign vrf_rd_valid = (sb_rd_blocked || fp_cancel) ? '0 : valu_raw_rd_valid;
  assign vrf_wr_valid = sb_wr_blocked ? '0 : valu_raw_wr_valid;
  assign bank_rd_ready = sb_rd_blocked ? '0 : vrf_rd_ready;
  assign bank_wr_ready = sb_wr_blocked ? '0 : vrf_wr_ready;
  for (genvar b = 0; b < Banks; b++) begin : g_bank_ready
    assign bank_ready[b] = bank_write[b] ? bank_wr_ready[b] : bank_rd_ready[b];
  end

  assign vrf_urgent = state == ROW_REDUCE || state == ROW_FOLD || c_row_access;
  // Element divide/remainder writes are monotonic. A masked final element
  // leaves the row busy until completion, which is conservative.
  wire [IndexBits-1:0] row_last = IndexBits'(VLEN / 8 - 1) >> d_size_q;
  wire element_row_done = d_muldiv && state == WRITE_REQ && elem_valid && elem_ready
      && (index_q & row_last) == row_last;
  assign row_wr_done = (fp_stream_active && fp_row_wr_valid && (&bank_wr_ready) && VLEN == 128)
      || (state == ROW_WRITE && (&vrf_rsp_valid) && (&bank_wr_ready)
          && !d_mask_result)
      || (state == ROW_FILL && (&bank_wr_ready))
      || (state == ROW_RESIZE && resize_fire && !need_high)
      || (row_vrf_access && (|row_vrf_wr_valid) && (&bank_wr_ready)
          && !d_mask_result && !row_reduce_op)
      || element_row_done || (c_row_access && c_row_write && (&bank_wr_ready));
  assign row_wr_reg = sb_wr_reg;
  `RAPT_SVA_IMPLY(clock, reset, VPU_LAUNCH_READ_ADDRESS, fl_rd_req, fl_addr_select)

  // ---- Decode, Geometry, FP Cluster, Row-SIMD, Element Subsys ----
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

  wire [8:0] fp_state_oh = {
      state == IDLE && issue_valid, state == FT_RSP, state == FR_RUN, state == FR_START,
      state == FP_STREAM, state == NEXT_ELEMENT, state == FP_RUN, state == FP_START,
      state == DECODE
  };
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

  // Cancel ownership and suppress VRF reads on the kill edge. The private
  // FP pipeline can clear in IDLE, before the next command reaches DECODE.
  // Keep VIQ cancellation off the arithmetic credit and read address paths.
  logic fp_clear_q;
  always_ff @(posedge clock) fp_clear_q <= !reset && fp_cancel;
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_CLEAR_IDLE, fp_clear_q, state == IDLE)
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
      .reset(reset || fp_clear_q),
      .commit_enable(!fp_pending && !fp_clear_q),
      .fp_cmd_in({command_q.insn, command_q.frs1, command_q.frm, command_q.fp_enabled}),
      .fp_csr_in({enabled_q, exec_vtype[5:3], exec_vtype[XLEN-1], sub_vtype, exec_vl,
                  exec_vstart, element_vlmax}),
      .fp_meta_in({sew_q, d_size_q, index_q, mask_q, bad_group}),
      .op_a({row_a_hi_q, a_q}),
      .op_b({row_b_hi_q, b_q}),
      .op_old({row_old_hi_q, old_q}),
      .fp_state_oh(fp_state_oh),
      .fp_elem_fb({elem_ready, elem_rsp_valid, elem_rdata}),
      .fp_bank_fb({bank_rd_ready, bank_wr_ready, vrf_rsp_valid, bank_lo64, bank_hi64}),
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
    element_lm = int'($signed(exec_vtype[2:0]));
    element_capacity = VLEN >> (int'(exec_vtype[5:3]) + 3);
    element_vlmax = IndexBits'(element_lm >= 0 ? element_capacity << element_lm
        : element_capacity >> (-element_lm));
  end

  rapt_vpu_geometry #(
      .ELEN(ELEN)
  ) u_geometry (
      .vtype(exec_vtype[7:0]),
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
  wire [63:0] fp_slide_scalar = exec_vtype[4:3] == 2'd2
      ? (command_q.frs1[63:32] == 32'hffffffff ? {32'd0, command_q.frs1[31:0]} : 64'h7fc00000)
      : command_q.frs1;
  wire [26:0] row_dec_flags = {d_integer, d_narrow, d_widen, d_wide_a, d_fixed, d_fraction, d_carry,
      d_muldiv, d_mac, d_merge, d_vs2, d_src_vector, d_mask_result, d_reduce, d_gather, d_slide,
      d_mask_scan, d_a_signed, d_b_signed, d_illegal, fp_recognized, d_mask_logic, d_mask_prefix,
      fp_slide1, fp_legal, d_extend, d_gather16};
  wire [20:0] row_state_oh = {state == DECODE, state == ROW_MASK_REQ,
      state == ROW_MASK_RSP, state == ROW_FILL, state == ROW_A_REQ, state == ROW_B_REQ,
      state == ROW_OLD_REQ, state == ROW_WRITE, state == ROW_MUL_LO, state == ROW_MUL_HI,
      state == ROW_MUL_OLD, state == ROW_MUL_DRAIN, state == ROW_RESIZE, state == ROW_REDUCE,
      state == ROW_FOLD, state == ROW_SLIDE_NEXT, state == ROW_CMP_OLD_REQ, state == ROW_SCAN_RSP,
      state == ROW_GATHER_HI, state == ROW_GATHER_EXEC, state == ROW_GATHER_WB};
  logic [36:0] row_ctrl_flags;
  logic [2*IndexBits+363:0] row_data_out;
  logic [3*Banks+2*Banks*RowBits+Banks*BankBits+Banks*(BankBits/8):0] row_vrf_out;
  assign {word_simd_op, row_simd_op, row_mul_op, row_resize_op, row_reduce_op, row_gather_op,
          slide_pair, read_b_first, row_b_ready, cmp_read_old, gather_in_range, row_single_source,
          three_reads, row_more, need_high, resize_b_hi_sel, mul_step, row_scan_decode,
          scan_illegal, scan_read_v0, row_first_read, row_decode_zero, row_fill_done,
          row_write_done, row_mul_write_done, resize_fire, resize_done, fold_done, seed_once,
          row_sat, v0_cache_valid_q, packed_old, row_scan_missing, row_gather_vv_op,
          gather_need_hi, gather_more_src, row_gather_wb_done} = row_ctrl_flags;
  assign {packed_count, packed_mask_data, packed_result, packed_result_hi, packed_byte_enable,
          packed_byte_enable_hi, seed_be, seed_word, next_word, next_row_index, mul_src_lo,
          mul_src_hi, row_scan_value} = row_data_out;
  assign {row_vrf_access, row_vrf_rd_valid, row_vrf_rd_row, row_vrf_rsp_ready, row_vrf_wr_valid,
          row_vrf_wr_row, row_vrf_wdata, row_vrf_be} = row_vrf_out;
  wire state_t row_begin = row_gather_op ? (gather_in_range ? A_REQ : ROW_FILL)
      : read_b_first ? ROW_B_REQ : cmp_read_old ? ROW_CMP_OLD_REQ
      : d_vs2 ? ROW_A_REQ : d_src_vector ? ROW_B_REQ : ROW_FILL;

  rapt_vpu_row_simd #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .OptimizeOperandReads(OptimizeOperandReads),
      .CachePredicate(CachePredicate),
      .PackLogic(PackLogic),
      .RowGather(RowGather),
      .Zvbb(Zvbb)
  ) u_row_simd (
      .clock(clock),
      .reset(reset),
      .kill_valid(kill_valid),
      .row_cmd_in({command_q.insn, command_q.rs1, d_fixed_op, d_alu_op, d_extend_shift}),
      .row_dec_flags(row_dec_flags),
      .row_csr_in({enabled_q, bad_group, exec_vtype[XLEN-1], exec_vtype[7:0], exec_vl,
                   exec_vstart, exec_vxrm, element_vlmax}),
      .row_exec_in({sew_q, a_size_q, g_d_size, index_q, packed_q, packed_predicate_q}),
      .op_a({row_a_hi_q, a_q}),
      .op_b({row_b_hi_q, b_q}),
      .op_old({row_old_hi_q, old_q}),
      .elem_row_links(elem_row_links),
      .row_bank_fb({bank_rd_ready, bank_wr_ready, vrf_rsp_valid, vrf_rsp_rdata}),
      .vrf_wr_snoop({vrf_snoop_valid, vrf_snoop_row, vrf_snoop_wdata, vrf_snoop_be}),
      .row_state_oh(row_state_oh),
      .gather_a_fire(state == A_REQ && elem_ready),
      .row_ctrl_flags(row_ctrl_flags),
      .row_data_out(row_data_out),
      .md_simd_req(md_simd_req),
      .mul_stall(mul_stall),
      .row_vrf_out(row_vrf_out)
  );

  assign execute_state = packed_q ? (packed_old ? OLD_REQ : WRITE_REQ)
      : ft_recognized ? FT_ROUTE : fp_recognized ? (fp_old ? OLD_REQ : FP_START)
      : d_mask_result ? MASK_WRITE_START : d_mac ? OLD_REQ : d_muldiv ? MULDIV_START : WRITE_REQ;

  /* verilator lint_off UNUSEDSIGNAL */
  wire [31:0] cfg_insn = idle_cfg_fast ? issue_insn : command_q.insn;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [XLEN-1:0] cfg_rs1 = idle_cfg_fast ? issue_rs1 : command_q.rs1;
  wire [XLEN-1:0] cfg_rs2 = idle_cfg_fast ? issue_rs2 : command_q.rs2;
  always_comb begin
    bad_group = !geometry_legal || ((d_iota || d_compress) && exec_vstart != 0)
        || (d_mask_prefix && (exec_vstart != 0
        || command_q.insn[11:7] == command_q.insn[24:20]
        || (!command_q.insn[25] && command_q.insn[11:7] == 0)));
    if (row_reduce_op) begin
      bad_group = exec_vstart != 0 || exec_vl > XLEN'(VLEN)
          || (!exec_vtype[2] && |(command_q.insn[22:20] & ((3'd1 << exec_vtype[1:0]) - 1'b1)));
    end
    cfg_vtype = XLEN'(cfg_insn[30:20]);
    cfg_avl = cfg_rs1;
    cfg_avl_max = cfg_insn[19:15] == 0 && cfg_insn[11:7] != 0;
    cfg_keep_vl = cfg_insn[19:15] == 0 && cfg_insn[11:7] == 0;
    if (cfg_insn[31:30] == 2'b11) begin
      cfg_vtype = XLEN'(cfg_insn[29:20]);
      cfg_avl = XLEN'(cfg_insn[19:15]);
      cfg_avl_max = 0;
      cfg_keep_vl = 0;
    end else if (cfg_insn[31]) cfg_vtype = cfg_rs2;
    csr_operand = command_q.insn[14] ? XLEN'(command_q.insn[19:15]) : command_q.rs1;
    csr_write = command_q.insn[13:12] == 1 || command_q.insn[19:15] != 0;
    csr_wdata = csr_operand;
    case (command_q.insn[13:12])
      2: csr_wdata = csr_rdata | csr_operand;
      3: csr_wdata = csr_rdata & ~csr_operand;
      default: ;
    endcase
  end

  wire [20:0] elem_dec_flags = {d_narrow, d_widen, d_fixed, d_fraction, d_carry, d_muldiv, d_mac,
      d_mask_result, d_mask_logic, d_mask_prefix, d_iota, d_compress, d_slide, d_gather,
      d_gather16, d_src_vector, d_extend, d_element_index, d_a_signed, d_b_signed, fp_recognized};
  wire [27:0] elem_state_oh = {state == REDUCE_RUN, state == REDUCE_START, state == MOVE_RUN,
      state == MOVE_START, state == SCAN_RUN, state == SCAN_START, state == MASK_WRITE_RUN,
      state == MASK_WRITE_START, state == MULDIV_RUN, state == MULDIV_START, state == FP_PIPE_WB,
      state == FT_RSP, state == FT_REQ, state == SCALAR_RSP, state == SCALAR_REQ,
      state == WRITE_RSP, state == WRITE_REQ, state == FILL_WORD, state == OLD_RSP,
      state == OLD_REQ, state == B_RSP, state == B_REQ, state == A_RSP, state == A_REQ,
      state == MASK_RSP, state == MASK_REQ, state == NEXT_ELEMENT, state == IDLE};
  logic [66:0] host_rsp;
  logic [3*Banks+Banks*RowBits+Banks*BankBits+Banks*(BankBits/8)-1:0] elem_bank_req;
  logic [26:0] elem_ctrl_out;
  logic [2*XLEN+2*RowBits+463:0] elem_data_out;
  assign {host_ready, host_pending, host_rsp_valid, host_rdata} = host_rsp;
  assign {bank_valid, bank_write, bank_row, bank_wdata, bank_be, bank_rsp_ready} = elem_bank_req;
  assign {elem_valid, elem_write, elem_rsp_valid, elem_rsp_ready, mask_cache_hit,
          mask_event, mask_value, fixed_saturated, slide_write, slide_read, slide_scalar, md_ready,
          md_valid, mw_ready, mw_done, s_ready, s_done, s_trap, c_ready, c_done, c_trap,
          c_row_access, c_row_write, c_row_rd_valid, r_ready, r_done, r_trap} = elem_ctrl_out;
  assign {elem_rdata, live_mask_byte, cached_predicate, md_result, md_addend, a_input, b_input,
          scalar_b, b_init, scalar_rd_val, s_value, c_copy_row, c_copy_rd_row} = elem_data_out;

  rapt_vpu_elem_subsys #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .CachePredicate(CachePredicate),
      .PackLogic(PackLogic),
      .Zvbb(Zvbb),
      .Zvkt(Zvkt),
      .AddrBits(AddrBits)
  ) u_elem_subsys (
      .clock(clock),
      .reset(reset),
      .elem_owner_in({!viq_busy, viq_busy, issue_valid, issue_ready}),
      .elem_cmd_in({command_q.insn, command_q.rs1, command_q.rs2, d_fixed_op, d_alu_op}),
      .elem_dec_flags(elem_dec_flags),
      .elem_csr_in({exec_vtype[XLEN-1], exec_vtype[4:3], sub_vtype, exec_vl, exec_vstart,
                    exec_vxrm, element_vlmax}),
      .elem_exec_in({sew_q, a_size_q, d_size_q, index_q, iota_count_q, a_q, b_q, old_q, md_result_q,
                     fp_result_q, mask_q, prefix_seen_q, packed_q}),
      .elem_packed_in({packed_mask_data, packed_result, packed_byte_enable}),
      .elem_fp_in({fp_wb_count_q, fp_pipe_op, selected_fp_valid, ft_recognized, fr_active}),
      .fp_elem_links(fp_elem_links),
      .md_simd_req(md_simd_req),
      .mul_stall(mul_stall),
      .elem_state_oh(elem_state_oh),
      .host_req({host_valid, host_write, host_addr, host_size, host_wdata, host_rsp_ready}),
      .host_rsp(host_rsp),
      .elem_bank_req(elem_bank_req),
      .elem_bank_fb({bank_ready, vrf_rsp_valid, vrf_rsp_rdata}),
      .elem_ready(elem_ready),
      .elem_ctrl_out(elem_ctrl_out),
      .elem_row_links(elem_row_links),
      .elem_data_out(elem_data_out)
  );

  // ---- VALU Execution FSM ----
  always_ff @(posedge clock) begin
    if (reset || fp_cancel) begin
      state <= IDLE;
      valu_cmd_q <= '0;
      valu_tag_q <= '0;
      valu_meta_q <= '0;
      valu_fast_committed_q <= 1'b0;
      valu_changes_csr_q <= 1'b0;
      exec_vill_q <= 1'b1;
      exec_vtype_low_q <= '0;
      exec_vl_q <= '0;
      exec_vstart_q <= '0;
      exec_vxrm_q <= '0;
      result_q <= '0;
      index_q <= '0;
      sew_q <= '0;
      a_size_q <= '0;
      d_size_q <= '0;
      a_q <= '0;
      row_a_hi_q <= '0;
      b_q <= '0;
      row_b_hi_q <= '0;
      row_old_hi_q <= '0;
      md_result_q <= '0;
      old_q <= '0;
      fp_result_q <= '0;
      fp_element_flags <= '0;
      saturated_q <= 1'b0;
      mask_q <= 1'b1;
      prefix_seen_q <= 1'b0;
      iota_count_q <= '0;
      enabled_q <= 1'b0;
      packed_q <= 1'b0;
      packed_predicate_q <= '0;
    end else begin
      case (state)
        IDLE: ;
        DECODE: begin
          if (!enabled_q || (d_illegal && !fp_recognized) || (fp_recognized && !fp_legal)) begin
            result_q.trap <= 1'b1;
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
              result_q.trap <= 1'b1;
              result_q.cause <= XLEN'(2);
              result_q.tval <= XLEN'(command_q.insn);
            end
            state <= COMPLETE;
          end else if (ft_scalar) begin
            index_q <= '0;
            sew_q <= exec_vtype[4:3];
            d_size_q <= exec_vtype[4:3];
            mask_q <= 1'b1;
            state <= FT_ROUTE;
          end else if (fr_recognized) state <= FR_START;
          else if (fp_stream_start) begin
            sew_q <= exec_vtype[4:3];
            d_size_q <= exec_vtype[4:3];
            state <= FP_STREAM;
          end else if (row_simd_op) begin
            if (exec_vtype[XLEN-1] || bad_group) begin
              result_q.trap <= 1'b1;
              result_q.cause <= XLEN'(2);
              result_q.tval <= XLEN'(command_q.insn);
              state <= COMPLETE;
            end else if (XLEN'(exec_vstart) >= exec_vl) begin
              result_q.dirty <= csr_dirty;
              result_q.fp_dirty <= fp_recognized;
              state <= valu_fast_committed_q ? IDLE : COMPLETE;
            end else begin
              index_q <= IndexBits'(exec_vstart) & ~(IndexBits'(15) >> g_d_size);
              sew_q <= g_d_size;
              a_size_q <= g_a_size;
              d_size_q <= g_d_size;
              a_q <= '0;
              row_a_hi_q <= '0;
              b_q <= row_gather_op ? '0 : fp_slide1 ? fp_slide_scalar : b_init;
              row_b_hi_q <= '0;
              row_old_hi_q <= '0;
              mask_q <= 1'b1;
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
          else if (RowSimd && d_mask_scan) begin
            if (scan_illegal) begin
              result_q.trap <= 1'b1;
              result_q.cause <= XLEN'(2);
              result_q.tval <= XLEN'(command_q.insn);
              state <= COMPLETE;
            end else if (exec_vl == 0) begin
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
            result_q.rd <= '0;
            result_q.value <= '0;
            result_q.trap <= 1'b1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
          end
          state <= COMPLETE;
        end
        SCALAR_CHECK: begin
          sew_q <= exec_vtype[4:3];
          if (exec_vtype[XLEN-1]) begin
            result_q.trap <= 1'b1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
            state <= COMPLETE;
          end else if (command_q.insn[14] && (exec_vstart != 0 || exec_vl == 0)) state <= FINISH;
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
          if (exec_vtype[XLEN-1] || bad_group) begin
            result_q.trap <= 1'b1;
            result_q.cause <= XLEN'(2);
            result_q.tval <= XLEN'(command_q.insn);
            state <= COMPLETE;
          end else begin
            packed_q <= word_simd_op;
            if (word_simd_op && XLEN'(exec_vstart) < exec_vl)
              index_q <= IndexBits'(exec_vstart) & ~(IndexBits'(7) >> exec_vtype[4:3]);
            else index_q <= IndexBits'(exec_vstart);
            sew_q <= exec_vtype[4:3];
            a_size_q <= g_a_size;
            d_size_q <= g_d_size;
            a_q <= '0;
            b_q <= b_init;
            mask_q <= 1'b1;
            state <= NEXT_ELEMENT;
          end
        end
        NEXT_ELEMENT: begin
          if (fp_pipe_op && selected_fp_valid) begin
            fp_result_q <= selected_fp_result;
            result_q.fflags <= result_q.fflags | selected_fp_flags;
            state <= FP_PIPE_WB;
          end else if (XLEN'(index_q) >= exec_vl) begin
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
            a_q <= '0;
            state <= WRITE_REQ;
          end
        end
        SLIDE_ROUTE: begin
          if (!slide_write) begin
            index_q <= index_q + 1'b1;
            state <= NEXT_ELEMENT;
          end else if (slide_read) state <= A_REQ;
          else begin
            a_q <= slide_scalar ? scalar_b : 64'b0;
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
          fp_element_flags <= '0;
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
            result_q.fp_write <= 1'b1;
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
                && XLEN'(index_q + 1'b1) < exec_vl && command_q.insn[25])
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
          state <= NEXT_ELEMENT;
        end
        FILL_WORD:
        if (elem_ready) begin
          if (XLEN'(next_word) >= exec_vl) state <= WRITE_RSP;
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
          state <= valu_fast_committed_q ? IDLE : COMPLETE;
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
          state <= (valu_fast_committed_q && !c_trap) ? IDLE : COMPLETE;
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
          state <= (valu_fast_committed_q && !r_trap) ? IDLE : COMPLETE;
        end
        ROW_MASK_REQ: if (&bank_rd_ready) state <= ROW_MASK_RSP;
        ROW_MASK_RSP: if (&vrf_rsp_valid) state <= d_mask_scan ? ROW_SCAN_RSP : row_begin;
        ROW_SCAN_RSP:
        if (&vrf_rsp_valid) begin
          result_q.rd <= command_q.insn[11:7];
          result_q.value <= command_q.insn[11:7] == 0 ? '0
              : row_scan_missing ? '1 : XLEN'(row_scan_value);
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end
        ROW_CMP_OLD_REQ: if (&bank_rd_ready) state <= ROW_A_REQ;
        ROW_FILL:
        if (&bank_wr_ready) begin
          if (XLEN'(next_row_index) >= exec_vl) begin
            result_q.dirty <= csr_dirty;
            state <= valu_fast_committed_q ? IDLE : COMPLETE;
          end else begin
            index_q <= next_row_index;
          end
        end
        ROW_A_REQ:
        if ((&bank_rd_ready) && (!row_gather_vv_op || (&vrf_rsp_valid))) begin
          if (cmp_read_old) old_q[15:0] <= bank_pairs[index_q[6:4]];
          if (row_gather_vv_op) state <= gather_need_hi ? ROW_GATHER_HI : ROW_GATHER_EXEC;
          else if (slide_pair) state <= ROW_SLIDE_NEXT;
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
        ROW_OLD_REQ: if ((&vrf_rsp_valid) && (&bank_rd_ready)) state <= ROW_MUL_LO;
        ROW_SLIDE_NEXT:
        if ((&vrf_rsp_valid) && (&bank_rd_ready)) begin
          {row_a_hi_q, a_q} <= {bank_hi64, bank_lo64};
          state <= ROW_WRITE;
        end
        ROW_WRITE:
        if ((&vrf_rsp_valid) && (&bank_wr_ready)) begin
          if (slide_pair) {row_a_hi_q, a_q} <= {bank_hi64, bank_lo64};
          if (!row_more) begin
            result_q.dirty <= csr_dirty;
            result_q.fp_dirty <= fp_recognized;
            state <= valu_fast_committed_q ? IDLE : COMPLETE;
          end else begin
            index_q <= next_row_index;
            if (!cmp_read_old && (&bank_rd_ready))
              state <= row_single_source ? ROW_WRITE : ROW_B_REQ;
            else state <= row_begin;
          end
        end
        ROW_MUL_LO: if (mul_step) state <= ROW_MUL_HI;
        ROW_MUL_HI:
        if (mul_step) begin
          if (!row_more) state <= ROW_MUL_DRAIN;
          else if (three_reads) state <= ROW_MUL_OLD;
          else begin
            index_q <= next_row_index;
            state <= ROW_MUL_LO;
          end
        end
        ROW_MUL_OLD:
        if (mul_step) begin
          index_q <= next_row_index;
          state <= ROW_MUL_LO;
        end
        ROW_MUL_DRAIN: ;
        ROW_REDUCE:
        if (&vrf_rsp_valid) begin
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
            state <= valu_fast_committed_q ? IDLE : COMPLETE;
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
            state <= valu_fast_committed_q ? IDLE : COMPLETE;
          end
        end
        ROW_GATHER_HI:
        if ((&vrf_rsp_valid) && (&bank_rd_ready)) begin
          {row_b_hi_q, b_q} <= {bank_hi64, bank_lo64};
          state <= ROW_GATHER_EXEC;
        end
        ROW_GATHER_EXEC:
        if ((&vrf_rsp_valid) && !gather_more_src && (!row_more || (&bank_rd_ready)))
          state <= ROW_GATHER_WB;
        ROW_GATHER_WB:
        if ((&bank_wr_ready) && (!row_more || (&vrf_rsp_valid))) begin
          if (row_more) begin
            // On a read stall the arbiter retains vs1 for ROW_A_REQ.
            // The accepted write must not be repeated.
            index_q <= next_row_index;
            if (&bank_rd_ready) state <= gather_need_hi ? ROW_GATHER_HI : ROW_GATHER_EXEC;
            else state <= ROW_A_REQ;
          end else begin
            result_q.dirty <= csr_dirty;
            state <= valu_fast_committed_q ? IDLE : COMPLETE;
          end
        end
        COMPLETE: if (rsp_ready) state <= IDLE;
        default: state <= IDLE;
      endcase

      // Reuse both operand registers for indices while vs2 streams from the
      // VRF. Only e8/ei16 needs the extra register loaded in ROW_GATHER_HI.
      if (row_gather_vv_op && (&vrf_rsp_valid) && (&bank_rd_ready)
          && (state == ROW_A_REQ || (state == ROW_GATHER_WB && row_more && (&bank_wr_ready))))
        {row_a_hi_q, a_q} <= {bank_hi64, bank_lo64};
      if (row_sat) saturated_q <= 1'b1;
      if (row_mul_write_done) begin
        result_q.dirty <= csr_dirty;
        state <= valu_fast_committed_q ? IDLE : COMPLETE;
      end

      // Capture each operand only when the corresponding request advances.
      if ((&vrf_rsp_valid) && row_mul_op
          && ((state == ROW_B_REQ || state == ROW_OLD_REQ) ? (&bank_rd_ready) : mul_step)) begin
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
        if (state == ROW_MUL_LO) begin
          if (d_mac) row_old_hi_q <= bank_hi64;
          else begin
            if (row_single_source) row_a_hi_q <= mul_src_hi;
            if (d_src_vector) row_b_hi_q <= mul_src_hi;
          end
        end
      end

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

      if (launch_fire) begin
        valu_cmd_q <= '{
            insn: issue_insn,
            rs1: issue_rs1,
            rs2: issue_rs2,
            frs1: issue_frs1,
            frm: issue_frm,
            fp_enabled: issue_fp_enabled
        };
        valu_tag_q <= issue_tag;
        valu_meta_q <= issue_metadata;
        valu_fast_committed_q <= issue_fast_committed;
        valu_changes_csr_q <= issue_changes_csr;
        enabled_q <= issue_snap_enabled;
        exec_vill_q <= issue_snap_vill;
        exec_vtype_low_q <= issue_snap_vtype_low;
        exec_vl_q <= issue_snap_vl;
        exec_vstart_q <= issue_snap_vstart;
        exec_vxrm_q <= issue_snap_vxrm;
        packed_q <= 1'b0;
        result_q <= '0;
        saturated_q <= 1'b0;
        prefix_seen_q <= 1'b0;
        iota_count_q <= '0;
        if (idle_cfg_fast) begin
          result_q.rd <= issue_insn[11:7];
          result_q.value <= cfg_result;
          result_q.dirty <= csr_dirty;
          state <= COMPLETE;
        end else if (fl_ok) begin
          index_q <= '0;
          sew_q <= issue_snap_vtype_low[4:3];
          a_size_q <= issue_snap_vtype_low[4:3];
          d_size_q <= issue_snap_vtype_low[4:3];
          a_q <= '0;
          row_a_hi_q <= '0;
          b_q <= fl_b_init;
          row_b_hi_q <= '0;
          row_old_hi_q <= '0;
          mask_q <= 1'b1;
          if (fl_is_fill) state <= ROW_FILL;
          else if (fl_rd_req && (&bank_rd_ready)) state <= fl_single_src ? ROW_WRITE : ROW_B_REQ;
          else state <= fl_uses_vs2 ? ROW_A_REQ : ROW_B_REQ;
        end else begin
          state <= DECODE;
        end
      end
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_SPECULATIVE, fp_pending,
                  !(|vrf_wr_valid) && !exec_csr && !rsp_valid && !csr_valid && !cfg_valid)
  `RAPT_SVA_IMPLY(clock, reset, VPU_MOVE_ROW_OWNED, c_row_access,
                  state == MOVE_RUN && viq_busy && (&bank_rd_ready) && (&bank_wr_ready))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MOVE_ROW_DATA, c_row_access && c_row_write, &vrf_rsp_valid)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VALU_NO_RSP_DROP_SB_RD, sb_blocks_rd_state && (|vrf_rsp_valid),
                  vrf_rsp_ready == '0)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VALU_NO_RSP_DROP_SB_WR, sb_blocks_wr_state && (|vrf_rsp_valid),
                  vrf_rsp_ready == '0)
endmodule
