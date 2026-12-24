`include "rapt_sva.svh"

// Parameterized 1..4-entry Vector Issue / Authorization Queue (VIQ).
// Supports speculative in-order enqueue from ROB/ALQ, exact flush/rewind/kill
// cancellation of un-authorized entries, ROB-head authorization with CSR
// snapshot capture, verified non-trapping fast-commit response generation,
// pre-decoded scoreboard register masks, and dual-pipe handoff to VALU/VLSU.
module rapt_vpu_viq #(
    parameter int Entries = 1,
    parameter int RobBits = 6,
    parameter int GenerationBits = 4,
    parameter int TagBits = RobBits + GenerationBits,
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int MetadataBits = 64,
    parameter bit ScalarFpAtHead = 0,
    parameter bit FastHandshake = 0,
    parameter bit FastResponse = FastHandshake,
    parameter bit Zvbb = 0,
    parameter bit PreviewFp = 0,
    parameter bit AllowFastCommit = (Entries > 1),
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int StartBits = $clog2(VLEN),
    parameter int ResultBits = 3 * XLEN + 78
) (
    input  logic                              clock,
    input  logic                              reset,
    // Architectural vector CSR state & live scalar FP/enable inputs
    input  logic                              vector_enabled,
    input  logic                              retire_cfg_valid,
    input  logic [IndexBits+8:0]              retire_cfg,
    input  logic [XLEN-1:0]                   arch_vtype,
    input  logic [XLEN-1:0]                   arch_vl,
    input  logic [StartBits-1:0]              arch_vstart,
    input  logic [1:0]                        arch_vxrm,
    input  logic [63:0]                       live_frs1,
    input  logic [2:0]                        live_frm,
    input  logic                              live_fp_enabled,
    // Speculative command enqueue
    input  logic                              cmd_valid,
    output logic                              cmd_ready,
    output logic                              cmd_space,
    input  logic [TagBits-1:0]                cmd_tag,
    input  logic [MetadataBits-1:0]           cmd_metadata,
    input  logic [31:0]                       cmd_insn,
    input  logic [XLEN-1:0]                   cmd_rs1,
    input  logic [XLEN-1:0]                   cmd_rs2,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                       cmd_frs1,
    input  logic [2:0]                        cmd_frm,
    input  logic                              cmd_fp_enabled,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                              host_block,
    // ROB head authorization
    input  logic                              authorize_valid,
    input  logic                              head_safe,
    output logic                              authorize_ready,
    input  logic [TagBits-1:0]                authorize_tag,
    output logic                              auth_head_valid,
    output logic [TagBits-1:0]                auth_head_tag,
    output logic                              auth_is_memory,
    output logic [4:0]                        auth_frs1,
    output logic                              authorized,
    // Cancellation: exact tag kill, full speculative flush, or ROB branch rewind
    input  logic                              kill_valid,
    input  logic [TagBits-1:0]                kill_tag,
    input  logic                              flush_spec_valid,
    input  logic                              rewind_valid,
    input  logic [RobBits-1:0]                rewind_owner,
    input  logic [RobBits-1:0]                rewind_head,
    output logic                              cancelled,
    output logic                              kill_blocked,
    // Scoreboard & pipe status
    input  logic                              valu_active,
    input  logic                              vlsu_active,
    input  logic                              valu_changes_csr,
    input  logic                              fast_fixed_done,
    output logic                              fixed_pending,
    input  logic                              vlsu_changes_csr,
    input  logic [TagBits-1:0]                valu_active_tag,
    input  logic [TagBits-1:0]                vlsu_active_tag,
    input  logic                              sb_can_launch,
    output logic [31:0]                       viq_auth_wr_mask,
    output logic                              cand_valid,
    output logic                              cand_is_mem,
    output logic                              cand_serial,
    output logic                              cand_chain_ok,
    output logic                              cand_uses_v0,
    output logic [31:0]                       cand_wr_mask,
    output logic [31:0]                       cand_rd_mask,
    // Launch to VALU / VLSU
    output logic                              fp_pending,
    output logic                              fp_cancel,
    output logic                              valu_issue_valid,
    input  logic                              valu_issue_ready,
    output logic                              vlsu_issue_valid,
    input  logic                              vlsu_issue_ready,
    output logic [TagBits-1:0]                issue_tag,
    output logic [MetadataBits-1:0]           issue_metadata,
    output logic [31:0]                       issue_insn,
    output logic [XLEN-1:0]                   issue_rs1,
    output logic [XLEN-1:0]                   issue_rs2,
    output logic [63:0]                       issue_frs1,
    output logic [2:0]                        issue_frm,
    output logic                              issue_fp_enabled,
    output logic                              issue_fast_committed,
    output logic                              issue_snap_enabled,
    output logic                              issue_snap_vill,
    output logic [7:0]                        issue_snap_vtype_low,
    output logic [IndexBits-1:0]              issue_snap_vl,
    output logic [StartBits-1:0]              issue_snap_vstart,
    output logic [1:0]                        issue_snap_vxrm,
    output logic                              issue_chain_wr,
    output logic                              issue_chain_rd,
    output logic [31:0]                       issue_wr_mask,
    output logic [31:0]                       issue_rd_mask,
    output logic                              issue_changes_csr,
    // Engine non-fast-commit result inputs
    input  logic                              valu_rsp_valid,
    output logic                              valu_rsp_ready,
    input  logic [TagBits-1:0]                valu_rsp_tag,
    input  logic [MetadataBits-1:0]           valu_rsp_metadata,
    input  logic [ResultBits-1:0]             valu_rsp_payload,
    input  logic                              vlsu_rsp_valid,
    output logic                              vlsu_rsp_ready,
    input  logic [TagBits-1:0]                vlsu_rsp_tag,
    input  logic [MetadataBits-1:0]           vlsu_rsp_metadata,
    input  logic [ResultBits-1:0]             vlsu_rsp_payload,
    // Core-facing response output
    output logic                              rsp_valid,
    input  logic                              rsp_ready,
    output logic [TagBits-1:0]                rsp_tag,
    output logic [MetadataBits-1:0]           rsp_metadata,
    output logic [ResultBits-1:0]             rsp_payload,
    output logic                              response_dropped,
    // Status
    output logic                              busy,
    output logic                              post_commit_busy,
    output logic [2:0]                        viq_count
);
  localparam int PtrBits  = (Entries > 1) ? $clog2(Entries) : 1;
  localparam int WrapBits = (Entries > 1) ? (PtrBits + 1) : 1;

  if (Entries < 1 || Entries > 4 || (Entries & (Entries - 1)) != 0) begin : g_bad_entries
    initial $fatal(1, "rapt_vpu_viq requires Entries in {1, 2, 4}");
  end

  typedef struct packed {
    logic [TagBits-1:0]       tag;
    logic [MetadataBits-1:0]  metadata;
    logic [31:0]              insn;
    logic [XLEN-1:0]          rs1;
    logic [XLEN-1:0]          rs2;
    logic [63:0]              frs1;
    logic [2:0]               frm;
    logic                     fp_enabled;
    logic                     is_memory;
    // Captured at ROB-head authorization
    logic                     fast_committed;
    logic                     snap_enabled;
    logic                     snap_vill;
    logic [7:0]               snap_vtype_low;
    logic [IndexBits-1:0]     snap_vl;
    logic [StartBits-1:0]     snap_vstart;
    logic [1:0]               snap_vxrm;
    logic                     chain_ok;
    logic                     chain_wr;
    logic                     chain_rd;
    logic                     uses_v0;
    logic                     serial_exec;
    logic                     changes_csr;
    logic [31:0]              wr_mask;
    logic [31:0]              rd_mask;
  } viq_entry_t;

  viq_entry_t q[Entries];
  logic [WrapBits-1:0] head_q, auth_q, tail_q;
  logic [2:0] occ_q, auth_cnt_q, spec_cnt_q;

  // Registered 1-entry fast-commit response buffer and stall-lock selector.
  logic                     fast_rsp_valid_q;
  logic [TagBits-1:0]       fast_rsp_tag_q;
  logic [MetadataBits-1:0]  fast_rsp_meta_q;
  logic                     rsp_lock_valid_q;
  logic [1:0]               rsp_lock_src_q;

  // Constant fast-commit result payload: trap=0, rd=0, value=0, dirty=1, fp=0.
  localparam int DirtyBitPos = 5 + 1 + 1 + 64;
  wire [ResultBits-1:0] fast_rsp_const_payload = ResultBits'(1) << DirtyBitPos;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [PtrBits-1:0] slot_idx(input logic [WrapBits-1:0] ptr);
    if (Entries == 1) return PtrBits'(0);
    else return ptr[PtrBits-1:0];
  endfunction

  function automatic logic [WrapBits-1:0] ptr_add(input logic [WrapBits-1:0] ptr,
                                                  input logic [2:0] delta);
    if (Entries == 1) return ptr ^ WrapBits'(delta[0]);
    else return ptr + WrapBits'(delta);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic rob_younger(input logic [RobBits-1:0] x, input logic [RobBits-1:0] owner,
                                       input logic [RobBits-1:0] head);
    return ((x < head) == (owner < head)) ? (x > owner) : (x < head);
  endfunction

  function automatic logic [31:0] reg_group_mask(input logic [4:0] base_reg,
                                                 input logic [3:0] count);
    logic [7:0] low_bits;
    case (count)
      4'd0:    low_bits = 8'h00;
      4'd1:    low_bits = 8'h01;
      4'd2:    low_bits = 8'h03;
      4'd3:    low_bits = 8'h07;
      4'd4:    low_bits = 8'h0f;
      4'd5:    low_bits = 8'h1f;
      4'd6:    low_bits = 8'h3f;
      4'd7:    low_bits = 8'h7f;
      default: low_bits = 8'hff;
    endcase
    return {24'd0, low_bits} << base_reg;
  endfunction

  // Occupancy counts derived cleanly from pointers.
  always_comb begin
    if (Entries == 1) begin
      occ_q      = 3'(head_q ^ tail_q);
      auth_cnt_q = 3'(head_q ^ auth_q);
      spec_cnt_q = 3'(auth_q ^ tail_q);
    end else begin
      // Subtract modulo the ring before extending to the status width.
      // At depth two, subtracting in three bits breaks on every fourth pop.
      occ_q      = 3'(WrapBits'(tail_q - head_q));
      auth_cnt_q = 3'(WrapBits'(auth_q - head_q));
      spec_cnt_q = 3'(WrapBits'(tail_q - auth_q));
    end
  end

  wire has_auth_entry = auth_cnt_q != 3'd0;
  wire has_spec_entry = spec_cnt_q != 3'd0;
  wire [PtrBits-1:0] head_idx = slot_idx(head_q);
  wire [PtrBits-1:0] auth_idx = slot_idx(auth_q);

  // Effective architectural CSRs at authorization (bypass same-cycle retiring vset).
  wire [XLEN-1:0] eff_vtype = retire_cfg_valid
      ? {retire_cfg[IndexBits+8], {(XLEN - 9) {1'b0}}, retire_cfg[IndexBits+:8]} : arch_vtype;
  wire [XLEN-1:0] eff_vl = retire_cfg_valid ? XLEN'(retire_cfg[IndexBits-1:0]) : arch_vl;
  wire [StartBits-1:0] eff_vstart = retire_cfg_valid ? '0 : arch_vstart;
  wire [1:0] eff_vxrm = arch_vxrm;

  // Check if any older authorized entry (still in VIQ or executing) mutates vector CSRs.
  logic older_viq_changes_csr;
  always_comb begin
    older_viq_changes_csr = 1'b0;
    viq_auth_wr_mask = 32'd0;
    for (int k = 0; k < Entries; k++) begin
      if (3'(k) < auth_cnt_q) begin
        automatic logic [PtrBits-1:0] idx = slot_idx(ptr_add(head_q, 3'(k)));
        older_viq_changes_csr |= q[idx].changes_csr;
        viq_auth_wr_mask |= q[idx].wr_mask;
      end
    end
  end
  wire csr_barrier_busy = older_viq_changes_csr || valu_changes_csr || vlsu_changes_csr;

  // ---- Decode + geometry + scoreboard masks for the entry at auth_q ----
  // Single-entry mode (Entries == 1) executes strictly one instruction at a time
  // with no fast-commit or dual-pipe scoreboard overlap, so omit the secondary
  // decode/geometry/mask cones cleanly.
  logic auth_fast_commit_ok, auth_fixed, fp_can_preview;
  logic [31:0] a_wr_mask, a_rd_mask;
  logic a_uses_v0, a_chain_ok, a_chain_wr, a_chain_rd, a_serial_exec, a_changes_csr;

  if (Entries > 1) begin : g_multi_decode
    wire [31:0] a_insn = q[auth_idx].insn;
    /* verilator lint_off UNUSEDSIGNAL */
    logic a_a_signed, a_b_signed, a_fraction, a_muldiv;
    /* verilator lint_on UNUSEDSIGNAL */
    logic a_config, a_csr, a_integer, a_memory, a_reduce, a_move, a_scalar_move;
    logic a_elem_idx, a_mask_scan, a_mask_prefix, a_iota, a_compress, a_slide;
    logic a_gather, a_gather16, a_src_vector, a_vs2, a_merge, a_mac;
    logic a_mask_result, a_mask_logic, a_carry, a_widen, a_wide_a, a_narrow;
    logic a_extend, a_illegal;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0] a_fixed_op;
    logic [1:0] a_extend_shift;
    logic [5:0] a_alu_op;
    logic [1:0] a_g_a_size, a_g_d_size;
    /* verilator lint_on UNUSEDSIGNAL */
    logic a_geom_legal;

    rapt_vpu_decode #(
        .Zvbb(Zvbb)
    ) u_auth_decode (
        .insn(a_insn),
        .is_config(a_config),
        .is_csr(a_csr),
        .is_integer(a_integer),
        .is_memory(a_memory),
        .is_reduce(a_reduce),
        .is_move(a_move),
        .is_scalar_move(a_scalar_move),
        .element_index(a_elem_idx),
        .is_mask_scan(a_mask_scan),
        .mask_prefix(a_mask_prefix),
        .iota(a_iota),
        .compress(a_compress),
        .slide(a_slide),
        .gather(a_gather),
        .gather16(a_gather16),
        .src_vector(a_src_vector),
        .uses_vs2(a_vs2),
        .merge(a_merge),
        .muldiv(a_muldiv),
        .mac(a_mac),
        .mask_result(a_mask_result),
        .mask_logic(a_mask_logic),
        .carry(a_carry),
        .widen(a_widen),
        .wide_a(a_wide_a),
        .narrow(a_narrow),
        .extend(a_extend),
        .a_signed(a_a_signed),
        .b_signed(a_b_signed),
        .fixed_point(auth_fixed),
        .fraction(a_fraction),
        .fixed_op(a_fixed_op),
        .extend_shift(a_extend_shift),
        .alu_op(a_alu_op),
        .illegal(a_illegal)
    );

    wire a_is_fp = a_insn[6:0] == 7'h57 && (a_insn[14:12] == 3'b001 || a_insn[14:12] == 3'b101);
    // Equal-width, lane-local operations are the only FP commands that can
    // chain. In particular, widening groups and mask destinations still drain.
    wire fp_fused = a_insn[31:29] == 3'b101;
    wire fp_stream = a_is_fp && (fp_fused || a_insn[31:26] inside {6'h00, 6'h02, 6'h24}
        || (a_insn[31:26] == 6'h27 && a_insn[14]));
    rapt_vpu_geometry #(
        .ELEN(ELEN)
    ) u_auth_geom (
        .vtype(eff_vtype[7:0]),
        .vd(a_insn[11:7]),
        .vs2(a_insn[24:20]),
        .vs1(a_insn[19:15]),
        .uses_vs2(a_vs2 || fp_stream),
        .src_vector(fp_stream ? !a_insn[14] : a_src_vector),
        .masked(!a_insn[25]),
        .mask_result(a_mask_result),
        .mask_logic(a_mask_logic),
        .mask_source(a_iota),
        .compress(a_compress),
        .slide_up(a_slide && !a_insn[26]),
        .gather(a_gather),
        .gather16(a_gather16),
        .widen(a_widen),
        .wide_a(a_wide_a),
        .narrow(a_narrow),
        .extend(a_extend),
        .extend_shift(a_extend_shift),
        .a_size(a_g_a_size),
        .d_size(a_g_d_size),
        .legal(a_geom_legal)
    );

    // Legality & fast-commit classification at ROB head.
    wire a_bad_group = !a_geom_legal || ((a_iota || a_compress) && eff_vstart != '0)
      || (a_mask_prefix && (eff_vstart != '0 || a_insn[11:7] == a_insn[24:20]
          || (!a_insn[25] && a_insn[11:7] == 5'd0)));
    wire [4:0] a_move_mask = a_insn[19:15];
    wire a_move_legal = a_move && !eff_vtype[XLEN-1] && a_insn[31:25] == 7'b1001111
      && (a_move_mask == 5'd0 || a_move_mask == 5'd1 || a_move_mask == 5'd3
          || a_move_mask == 5'd7)
      && (a_insn[24:20] & a_move_mask) == 5'd0 && (a_insn[11:7] & a_move_mask) == 5'd0;
    wire signed [3:0] a_lm_s = {eff_vtype[2], eff_vtype[2:0]};
    wire [3:0] a_base_regs = (a_lm_s > 0) ? (4'd1 << eff_vtype[1:0]) : 4'd1;
    wire [3:0] a_wide_regs = a_lm_s < 0 ? 4'd1
        : a_lm_s < 3 ? (4'd2 << eff_vtype[1:0]) : 4'd8;
    // vrgatherei16 reads EMUL = LMUL * 16 / SEW index registers.
    wire signed [3:0] a_idx_lm = a_lm_s + 4'sd1 - $signed({2'b00, eff_vtype[4:3]});
    wire [3:0] a_idx_regs = a_idx_lm > 0 ? (4'd1 << a_idx_lm[1:0]) : 4'd1;
    wire a_red_wide = a_insn[14:12] == 3'd0;
    wire a_reduce_legal = a_reduce && !eff_vtype[XLEN-1] && eff_vstart == '0
      && !(|eff_vtype[XLEN-1:8])
      && int'(a_lm_s) >= -$clog2(ELEN / 8) && int'(a_lm_s) <= 3
      && (8 << eff_vtype[5:3]) <= ELEN
      && (a_lm_s >= 0 || (8 << eff_vtype[5:3]) <= (ELEN >> (-int'(a_lm_s))))
      && (int'(a_insn[24:20]) & (int'(a_base_regs) - 1)) == 0
      && eff_vl <= XLEN'(VLEN)
      && ((a_insn[14:12] == 3'd2 && a_insn[31:29] == 3'd0)
          || (a_red_wide && a_insn[31:27] == 5'b11000 && (16 << eff_vtype[5:3]) <= ELEN));

    assign fp_can_preview = fp_stream && vector_enabled && live_fp_enabled && live_frm <= 3'd4
        && !eff_vtype[XLEN-1] && !a_bad_group && eff_vstart == 0 && eff_vl != 0
        && (eff_vtype[5:3] == 3'd2 || (ELEN >= 64 && eff_vtype[5:3] == 3'd3));

    assign auth_fast_commit_ok = AllowFastCommit && vector_enabled
      && !eff_vtype[XLEN-1] && (eff_vstart == '0) && (eff_vl <= XLEN'(VLEN))
      && !a_illegal && !a_is_fp && !a_config && !a_csr && !a_memory
      && !a_scalar_move && !a_mask_scan
      && ((a_integer && !a_bad_group) || a_move_legal || a_reduce_legal);

    // Conservative 32-bit VRF read/write masks & chaining eligibility at authorization.
    // Share exactly 3 register-group mask builders (vd, vs2, vs1) across all classes.
    logic [3:0] a_vd_cnt, a_vs2_cnt, a_vs1_cnt;
    logic a_vd_is_wr, a_vd_is_rd, a_rd_v0;
    always_comb begin
      automatic logic masked = !a_insn[25];
      a_vd_cnt      = 4'd0;
      a_vs2_cnt     = 4'd0;
      a_vs1_cnt     = 4'd0;
      a_vd_is_wr    = 1'b0;
      a_vd_is_rd    = 1'b0;
      a_rd_v0       = 1'b0;
      a_uses_v0     = 1'b0;
      a_chain_ok    = 1'b0;
      a_chain_wr    = 1'b0;
      a_chain_rd    = 1'b0;
      a_serial_exec = 1'b0;
      a_changes_csr = 1'b0;

      if (!vector_enabled || (a_illegal && !a_is_fp)) begin
        a_serial_exec = 1'b1;
      end else if (a_config || a_csr) begin
        a_serial_exec = 1'b1;
        a_changes_csr = 1'b1;
      end else if (a_memory) begin
        automatic logic is_ld = a_insn[6:0] == 7'h07;
        automatic logic indexed = a_insn[26];
        automatic logic whole = a_insn[27:26] == 2'd0 && a_insn[24:20] == 5'b01000;
        automatic logic mask_xfer = a_insn[27:26] == 2'd0 && a_insn[24:20] == 5'b01011;
        automatic logic fof = is_ld && a_insn[27:26] == 2'd0 && a_insn[24:20] == 5'b10000;
        automatic logic [1:0] w_sz = (a_insn[14:12] == 3'b000) ? 2'd0
          : (a_insn[14:12] == 3'b101) ? 2'd1
          : (a_insn[14:12] == 3'b110) ? 2'd2 : 2'd3;
        automatic logic [1:0] d_sz = indexed ? eff_vtype[4:3] : w_sz;
        automatic int signed d_emul = int'(a_lm_s) + int'(d_sz) - int'(eff_vtype[5:3]);
        automatic int signed i_emul = int'(a_lm_s) + int'(w_sz) - int'(eff_vtype[5:3]);
        automatic int unsigned flds = int'(a_insn[31:29]) + 1;
        // Each field has its own monotonic VRF byte stream. Memory beat
        // alignment does not imply a complete register, even for one field.
        automatic logic chain_stream = !indexed && (flds == 1 || whole
            || (a_insn[27:26] == 2'd0 && !fof));
        automatic int unsigned span_i = whole ? flds : mask_xfer ? 1
          : (d_emul > 0 ? (flds << d_emul) : flds);
        automatic int unsigned idx_i = i_emul > 0 ? (1 << i_emul) : 1;
        a_vd_cnt = span_i > 8 ? 4'd8 : 4'(span_i);
        a_vd_is_wr = is_ld;
        a_vd_is_rd = !is_ld;
        a_vs2_cnt = indexed ? (idx_i > 8 ? 4'd8 : 4'(idx_i)) : 4'd0;
        a_uses_v0 = masked && !whole && !mask_xfer;
        a_rd_v0 = a_uses_v0;
        a_chain_ok = (eff_vstart == '0);
        a_chain_wr = is_ld && chain_stream;
        a_chain_rd = !is_ld && !masked && chain_stream;
        a_changes_csr = fof || (eff_vstart != '0);
      end else if (a_is_fp) begin
        // Fused ops read vd even with vm=1. Other equal-width operations
        // preserve disabled bytes through write enables, without reading vd.
        a_vd_cnt = fp_stream ? a_base_regs : a_wide_regs;
        a_vd_is_wr = 1'b1;
        a_vd_is_rd = !fp_stream || fp_fused;
        a_vs2_cnt = a_vd_cnt;
        a_vs1_cnt = fp_stream && a_insn[14] ? 4'd0 : a_vd_cnt;
        a_uses_v0 = masked;
        a_rd_v0 = masked;
        a_chain_ok = fp_stream && eff_vstart == '0 && VLEN == 128;
        a_chain_wr = a_chain_ok;
        a_serial_exec = !fp_stream;
        a_changes_csr = (eff_vstart != '0);
      end else if (a_move) begin
        automatic logic [3:0] nr = 4'(a_insn[17:15]) + 4'd1;
        a_vd_cnt = nr;
        a_vd_is_wr = 1'b1;
        a_vs2_cnt = nr;
        a_chain_ok = 1'b0;
        a_chain_wr = (eff_vstart == '0);
        a_serial_exec = 1'b1;
        a_changes_csr = (eff_vstart != '0);
      end else if (a_scalar_move) begin
        a_vd_cnt = a_insn[14] ? 4'd1 : 4'd0;
        a_vd_is_wr = a_insn[14];
        a_vs2_cnt = a_insn[14] ? 4'd0 : 4'd1;
        a_changes_csr = (eff_vstart != '0);
      end else if (a_mask_scan) begin
        a_vs2_cnt = 4'd1;
        a_uses_v0 = masked;
        a_rd_v0 = masked;
        a_serial_exec = 1'b1;
        a_changes_csr = (eff_vstart != '0);
      end else if (a_reduce) begin
        a_vd_cnt = 4'd1;
        a_vd_is_wr = 1'b1;
        a_vs2_cnt = a_base_regs;
        a_vs1_cnt = 4'd1;
        a_uses_v0 = masked;
        a_rd_v0 = masked;
        a_serial_exec = 1'b1;
        a_changes_csr = (eff_vstart != '0);
      end else if (a_integer) begin
        a_vd_cnt = a_mask_result ? 4'd1 : (a_widen ? a_wide_regs : a_base_regs);
        a_vd_is_wr = 1'b1;
        a_vd_is_rd = a_mac || masked;
        a_vs2_cnt = a_vs2 ? ((a_narrow || a_wide_a) ? a_wide_regs
            : (a_mask_logic || a_mask_prefix || a_iota) ? 4'd1 : a_base_regs) : 4'd0;
        a_vs1_cnt = a_src_vector ? ((a_mask_logic || a_compress) ? 4'd1
            : a_gather16 ? a_idx_regs : a_base_regs) : 4'd0;
        a_uses_v0 = masked || a_merge || a_carry;
        a_rd_v0 = a_uses_v0;
        // Both the row multiplier and the element divider honor the older
        // memory operation's remaining read and write masks.
        a_chain_ok = (eff_vstart == '0) && !a_gather && !a_compress
          && !a_iota && !a_mask_prefix;
        a_chain_wr = (eff_vstart == '0) && !a_mask_result && !a_gather && !a_compress
          && !a_iota && !a_mask_prefix && !a_extend && !a_elem_idx;
        a_serial_exec = 1'b0;
        // Only vstart needs the general CSR barrier. The sticky bit is
        // accumulated independently, and vxrm is frozen at authorization.
        a_changes_csr = (eff_vstart != '0);
      end else begin
        a_serial_exec = 1'b1;
      end
    end
    wire [31:0] a_vd_mask = reg_group_mask(a_insn[11:7], a_vd_cnt);
    wire [31:0] a_vs2_mask = reg_group_mask(a_insn[24:20], a_vs2_cnt);
    wire [31:0] a_vs1_mask = reg_group_mask(a_insn[19:15], a_vs1_cnt);
    assign a_wr_mask = a_vd_is_wr ? a_vd_mask : 32'd0;
    assign a_rd_mask = (a_vd_is_rd ? a_vd_mask : 32'd0) | a_vs2_mask | a_vs1_mask
        | (a_rd_v0 ? 32'h1 : 32'd0);
  end else begin : g_single_decode
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_eff_vl = |eff_vl[XLEN-1:IndexBits];
    /* verilator lint_on UNUSEDSIGNAL */
    assign fp_can_preview = 1'b0;
    assign auth_fast_commit_ok = 1'b0;
    assign auth_fixed = 1'b0;
    assign a_wr_mask           = 32'd0;
    assign a_rd_mask           = 32'd0;
    assign a_uses_v0           = 1'b0;
    assign a_chain_ok          = 1'b0;
    assign a_chain_wr          = 1'b0;
    assign a_chain_rd          = 1'b0;
    assign a_serial_exec       = 1'b1;
    assign a_changes_csr       = 1'b0;
  end

  // ---- Cancellation logic (speculative entries only; authorized are irrevocable!) ----
  logic       spec_kill_hit;
  logic [2:0] spec_kill_off;
  logic       auth_kill_match;

  always_comb begin
    spec_kill_hit = 1'b0;
    spec_kill_off = spec_cnt_q;
    if (flush_spec_valid && has_spec_entry) begin
      spec_kill_hit = 1'b1;
      spec_kill_off = 3'd0;
    end else if ((rewind_valid || kill_valid) && has_spec_entry) begin
      for (int k = 0; k < Entries; k++) begin
        if (!spec_kill_hit && 3'(k) < spec_cnt_q) begin
          automatic logic [PtrBits-1:0] idx = slot_idx(ptr_add(auth_q, 3'(k)));
          if ((rewind_valid && rob_younger(
                  q[idx].tag[RobBits-1:0], rewind_owner, rewind_head
              )) || (kill_valid && q[idx].tag == kill_tag)) begin
            spec_kill_hit = 1'b1;
            spec_kill_off = 3'(k);
          end
        end
      end
    end

    auth_kill_match = 1'b0;
    if (kill_valid) begin
      for (int k = 0; k < Entries; k++) begin
        if (3'(k) < auth_cnt_q) begin
          automatic logic [PtrBits-1:0] idx = slot_idx(ptr_add(head_q, 3'(k)));
          if (q[idx].tag == kill_tag) auth_kill_match = 1'b1;
        end
      end
      if (valu_active && !fp_pending && valu_active_tag == kill_tag) auth_kill_match = 1'b1;
      if (vlsu_active && vlsu_active_tag == kill_tag) auth_kill_match = 1'b1;
      if (fast_rsp_valid_q && fast_rsp_tag_q == kill_tag) auth_kill_match = 1'b1;
    end
  end

  wire auth_slot_killed = spec_kill_hit && (spec_kill_off == 3'd0);
  wire cmd_same_cycle_kill = flush_spec_valid
      || (rewind_valid && rob_younger(cmd_tag[RobBits-1:0], rewind_owner, rewind_head))
      || (kill_valid && kill_tag == cmd_tag);

  // Each engine stays active through its response handshake, including a
  // stalled final load. Only registered occupancy may steer scalar issue.
  wire single_entry_idle = (Entries > 1) || (!valu_active && !vlsu_active && !fast_rsp_valid_q);
  assign cmd_space = !host_block && (occ_q < 3'(Entries)) && single_entry_idle;
  assign cmd_ready = cmd_space && !reset && !flush_spec_valid;
  wire cmd_fire = cmd_valid && cmd_ready;

  assign cancelled = !reset && (spec_kill_hit || (cmd_fire && cmd_same_cycle_kill));
  assign kill_blocked = !reset && auth_kill_match;

  // ---- ROB head authorization ----
  assign auth_head_valid = !reset && has_spec_entry && !auth_slot_killed;
  assign auth_head_tag   = q[auth_idx].tag;
  assign auth_is_memory  = q[auth_idx].is_memory;
  assign auth_frs1       = q[auth_idx].insn[19:15];

  wire auth_tag_match = authorize_valid && head_safe && has_spec_entry
      && !auth_slot_killed && (authorize_tag == q[auth_idx].tag);
  wire fast_rsp_can_accept = !fast_rsp_valid_q;
  // Count irrevocable fixed ops, including queued entries and the active
  // VALU. A bypassed response or speculative flush cannot release this fence.
  // Serial/CSR operations wait through the last OR edge. Memory can overlap.
  logic [$clog2(Entries+2)-1:0] fixed_count_q;
  assign fixed_pending = AllowFastCommit && fixed_count_q != '0;
  assign authorize_ready = !reset && auth_tag_match && !csr_barrier_busy
      && !(fixed_pending && a_serial_exec)
      && (!auth_fast_commit_ok || fast_rsp_can_accept);
  wire auth_fire = authorize_valid && authorize_ready;
  wire fast_fixed_auth = auth_fire && auth_fast_commit_ok && auth_fixed;
  always_ff @(posedge clock) begin
    if (reset) fixed_count_q <= '0;
    else if (fast_fixed_auth != fast_fixed_done) begin
      if (fast_fixed_auth) fixed_count_q <= fixed_count_q + 1'b1;
      else fixed_count_q <= fixed_count_q - 1'b1;
    end
  end
  `RAPT_SVA_IMPLY(clock, reset, VPU_FIXED_OWNER, fast_fixed_done, fixed_pending)

  // ---- Head launch to VALU or VLSU ----
  // Support optional 0-cycle DirectIssue (FastHandshake) when VIQ has no older authorized entry.
  // A core grants architectural ownership only to the ROB head. While an
  // immediately preceding VLSU instruction is at the head, let the next FP
  // instruction read released rows and compute into the private result FIFO.
  // Keep the speculative VIQ entry until authorization. No VRF/CSR writes,
  // completion or retirement may escape before the matching grant.
  wire preview = PreviewFp && !has_auth_entry && auth_head_valid && !auth_fire
      && !csr_barrier_busy && !valu_active && vlsu_active && fp_can_preview
      && q[auth_idx].tag[RobBits-1:0] == vlsu_active_tag[RobBits-1:0] + 1'b1;
  wire same_snapshot = vector_enabled && live_fp_enabled && !eff_vtype[XLEN-1]
      && eff_vstart == '0 && eff_vl[IndexBits-1:0] == q[auth_idx].snap_vl
      && eff_vtype[7:0] == q[auth_idx].snap_vtype_low && live_frm == q[auth_idx].frm
      && (!q[auth_idx].insn[14] || live_frs1 == q[auth_idx].frs1);
  wire promote = fp_pending && auth_fire && same_snapshot;
  assign fp_cancel = fp_pending && (auth_slot_killed || (auth_fire && !same_snapshot));
  wire direct_auth_launch = FastHandshake && !has_auth_entry && auth_fire && !fp_pending;
  wire direct = direct_auth_launch || preview;
  // Direct launch and FP preview require an empty authorized prefix.
  // The stored payload is always at head. Select the live CSR snapshot
  // from registered occupancy, keeping kill/rewind on the valid path only.
  wire use_live = !has_auth_entry;
  wire head_is_mem = q[head_idx].is_memory;
  `RAPT_SVA_IMPLY(clock, reset, VPU_VIQ_DIRECT_HEAD, direct, head_idx == auth_idx)

  assign cand_valid    = !reset && (has_auth_entry || direct);
  assign cand_is_mem   = head_is_mem;
  assign cand_serial   = (Entries == 1) ? 1'b1
      : (use_live ? a_serial_exec : q[head_idx].serial_exec);
  assign cand_chain_ok = (Entries == 1) ? 1'b0
      : (use_live ? a_chain_ok : q[head_idx].chain_ok);
  assign cand_uses_v0  = (Entries == 1) ? 1'b0
      : (use_live ? a_uses_v0 : q[head_idx].uses_v0);
  assign cand_wr_mask  = (Entries == 1) ? 32'd0
      : (use_live ? a_wr_mask : q[head_idx].wr_mask);
  assign cand_rd_mask  = (Entries == 1) ? 32'd0
      : (use_live ? a_rd_mask : q[head_idx].rd_mask);

  assign valu_issue_valid = cand_valid && !head_is_mem && sb_can_launch;
  assign vlsu_issue_valid = cand_valid && head_is_mem && sb_can_launch;
  wire valu_launch_fire = valu_issue_valid && valu_issue_ready;
  wire vlsu_launch_fire = vlsu_issue_valid && vlsu_issue_ready;
  wire launch_fire = valu_launch_fire || vlsu_launch_fire;
  wire preview_fire = preview && valu_launch_fire;
  always_ff @(posedge clock) begin
    if (reset || fp_cancel || promote) fp_pending <= 1'b0;
    else if (preview_fire) fp_pending <= 1'b1;
  end

  assign issue_tag            = q[head_idx].tag;
  assign issue_metadata       = q[head_idx].metadata;
  assign issue_insn           = q[head_idx].insn;
  assign issue_rs1            = q[head_idx].rs1;
  assign issue_rs2            = q[head_idx].rs2;
  assign issue_frs1           = use_live && ScalarFpAtHead ? live_frs1 : q[head_idx].frs1;
  assign issue_frm            = use_live && ScalarFpAtHead ? live_frm : q[head_idx].frm;
  assign issue_fp_enabled     = use_live && ScalarFpAtHead
      ? live_fp_enabled : q[head_idx].fp_enabled;
  assign issue_fast_committed = !AllowFastCommit ? 1'b0
      : (use_live ? auth_fast_commit_ok : q[head_idx].fast_committed);
  assign issue_snap_enabled   = use_live ? vector_enabled : q[head_idx].snap_enabled;
  assign issue_snap_vill      = use_live ? eff_vtype[XLEN-1] : q[head_idx].snap_vill;
  assign issue_snap_vtype_low = use_live ? eff_vtype[7:0] : q[head_idx].snap_vtype_low;
  assign issue_snap_vl        = use_live
      ? eff_vl[IndexBits-1:0] : q[head_idx].snap_vl;
  assign issue_snap_vstart    = use_live ? eff_vstart : q[head_idx].snap_vstart;
  assign issue_snap_vxrm      = use_live ? eff_vxrm : q[head_idx].snap_vxrm;
  assign issue_chain_wr       = (Entries == 1) ? 1'b0
      : (use_live ? a_chain_wr : q[head_idx].chain_wr);
  assign issue_chain_rd       = (Entries == 1) ? 1'b0
      : (use_live ? a_chain_rd : q[head_idx].chain_rd);
  assign issue_wr_mask        = cand_wr_mask;
  assign issue_rd_mask        = cand_rd_mask;
  assign issue_changes_csr    = (Entries == 1) ? 1'b0
      : (use_live ? a_changes_csr : q[head_idx].changes_csr);

  // ---- Response arbiter: fast_rsp_q > vlsu_rsp > valu_rsp > fast_rsp_bypass ----
  // Lock selected source while stalled so rsp_* stays stable under backpressure.
  wire fast_rsp_bypass = AllowFastCommit && FastResponse && auth_fire && auth_fast_commit_ok
      && !fast_rsp_valid_q && !vlsu_rsp_valid && !valu_rsp_valid;
  wire [1:0] free_rsp_src = (AllowFastCommit && fast_rsp_valid_q) ? 2'd0
      : vlsu_rsp_valid ? 2'd1
      : valu_rsp_valid ? 2'd2 : 2'd3;
  wire [1:0] rsp_src = rsp_lock_valid_q ? rsp_lock_src_q : free_rsp_src;
  wire sel_fast_q = AllowFastCommit && (rsp_src == 2'd0) && fast_rsp_valid_q;
  wire sel_vlsu   = (rsp_src == 2'd1) && vlsu_rsp_valid;
  wire sel_valu   = (rsp_src == 2'd2) && valu_rsp_valid;
  wire sel_bypass = AllowFastCommit && (rsp_src == 2'd3) && fast_rsp_bypass;

  assign rsp_valid = !reset && (sel_fast_q || sel_vlsu || sel_valu || sel_bypass);
  assign rsp_tag = !AllowFastCommit ? (sel_vlsu ? vlsu_rsp_tag : valu_rsp_tag)
      : sel_fast_q ? fast_rsp_tag_q
      : sel_vlsu ? vlsu_rsp_tag
      : sel_valu ? valu_rsp_tag : q[auth_idx].tag;
  assign rsp_metadata = !AllowFastCommit ? (sel_vlsu ? vlsu_rsp_metadata : valu_rsp_metadata)
      : sel_fast_q ? fast_rsp_meta_q
      : sel_vlsu ? vlsu_rsp_metadata
      : sel_valu ? valu_rsp_metadata : q[auth_idx].metadata;
  assign rsp_payload = !AllowFastCommit ? (sel_vlsu ? vlsu_rsp_payload : valu_rsp_payload)
      : sel_fast_q ? fast_rsp_const_payload
      : sel_vlsu ? vlsu_rsp_payload
      : sel_valu ? valu_rsp_payload : fast_rsp_const_payload;

  assign vlsu_rsp_ready = !reset && sel_vlsu && rsp_ready;
  assign valu_rsp_ready = !reset && sel_valu && rsp_ready;
  assign response_dropped = 1'b0;

  // Status outputs (purely registered so downstream blocks cannot loop back into VIQ).
  assign authorized = !reset && (has_auth_entry || (valu_active && !fp_pending)
      || vlsu_active || fast_rsp_valid_q);
  // Ownership drives the host/engine address mux. Mask only the external
  // busy indication on reset, leaving the internal select purely registered.
  assign busy = (occ_q != 3'd0) || valu_active || vlsu_active || fast_rsp_valid_q;
  assign post_commit_busy = authorized;
  assign viq_count = occ_q;

  // ---- Sequential VIQ state update ----
  wire [WrapBits-1:0] tail_after_kill = spec_kill_hit ? ptr_add(auth_q, spec_kill_off) : tail_q;

  always_ff @(posedge clock) begin
    if (reset) begin
      head_q <= '0;
      auth_q <= '0;
      tail_q <= '0;
      fast_rsp_valid_q <= 1'b0;
      fast_rsp_tag_q <= '0;
      fast_rsp_meta_q <= '0;
      rsp_lock_valid_q <= 1'b0;
      rsp_lock_src_q <= 2'd0;
      for (int i = 0; i < Entries; i++) q[i] <= '0;
    end else begin
      // Response stall lock: if bypass stalled, fast_rsp_valid_q takes over as src 0.
      if (rsp_valid && !rsp_ready) begin
        rsp_lock_valid_q <= 1'b1;
        rsp_lock_src_q   <= sel_bypass ? 2'd0 : rsp_src;
      end else begin
        rsp_lock_valid_q <= 1'b0;
      end
      // Fast-commit response buffer (pruned when !AllowFastCommit)
      if (AllowFastCommit) begin
        if (fast_rsp_valid_q && rsp_ready) begin
          fast_rsp_valid_q <= 1'b0;
        end
        if (auth_fire && auth_fast_commit_ok && !(sel_bypass && rsp_ready)) begin
          fast_rsp_valid_q <= 1'b1;
          fast_rsp_tag_q   <= q[auth_idx].tag;
          fast_rsp_meta_q  <= q[auth_idx].metadata;
        end
      end

      // Enqueue into tail (after any cancellation applied to speculative suffix).
      // Auth-only fields (fast_committed, changes_csr, wr_mask, rd_mask, snap_*)
      // are captured on authorization. Previewed operands are revalidated there.
      if (cmd_fire && !cmd_same_cycle_kill) begin
        automatic logic [PtrBits-1:0] enq_idx = slot_idx(tail_after_kill);
        q[enq_idx].tag       <= cmd_tag;
        q[enq_idx].metadata  <= cmd_metadata;
        q[enq_idx].insn      <= cmd_insn;
        q[enq_idx].rs1       <= cmd_rs1;
        q[enq_idx].rs2       <= cmd_rs2;
        if (!ScalarFpAtHead) begin
          q[enq_idx].frs1       <= cmd_frs1;
          q[enq_idx].frm        <= cmd_frm;
          q[enq_idx].fp_enabled <= cmd_fp_enabled;
        end
        q[enq_idx].is_memory <= (cmd_insn[6:0] == 7'h07 || cmd_insn[6:0] == 7'h27);
        tail_q <= ptr_add(tail_after_kill, 3'd1);
      end else if (spec_kill_hit) begin
        tail_q <= tail_after_kill;
      end

      // Recheck speculative FP operands at authorization. On a changed
      // snapshot discard the private results and issue normally from head_q.
      if (preview_fire) begin
        q[auth_idx].frs1 <= live_frs1;
        q[auth_idx].frm <= live_frm;
        q[auth_idx].snap_vtype_low <= eff_vtype[7:0];
        q[auth_idx].snap_vl <= eff_vl[IndexBits-1:0];
      end
      if (auth_fire) begin
        if (ScalarFpAtHead) begin
          q[auth_idx].frs1       <= live_frs1;
          q[auth_idx].frm        <= live_frm;
          q[auth_idx].fp_enabled <= live_fp_enabled;
        end
        q[auth_idx].fast_committed <= auth_fast_commit_ok;
        q[auth_idx].snap_enabled   <= vector_enabled;
        q[auth_idx].snap_vill      <= eff_vtype[XLEN-1];
        q[auth_idx].snap_vtype_low <= eff_vtype[7:0];
        q[auth_idx].snap_vl        <= eff_vl[IndexBits-1:0];
        q[auth_idx].snap_vstart    <= eff_vstart;
        q[auth_idx].snap_vxrm      <= eff_vxrm;
        if (Entries > 1) begin
          q[auth_idx].chain_ok    <= a_chain_ok;
          q[auth_idx].chain_wr    <= a_chain_wr;
          q[auth_idx].chain_rd    <= a_chain_rd;
          q[auth_idx].uses_v0     <= a_uses_v0;
          q[auth_idx].serial_exec <= a_serial_exec;
          q[auth_idx].changes_csr <= a_changes_csr;
          q[auth_idx].wr_mask     <= a_wr_mask;
          q[auth_idx].rd_mask     <= a_rd_mask;
        end
        auth_q <= ptr_add(auth_q, 3'd1);
      end

      // Launch from head_q (or direct launch of auth_q)
      if ((launch_fire && !preview) || promote) begin
        head_q <= ptr_add(head_q, 3'd1);
      end
    end
  end

  // Safety SVAs
`ifdef RAPT_SVA_ACTIVE
  logic                    sva_rsp_hold_q;
  logic [TagBits-1:0]      sva_rsp_tag_q;
  logic [MetadataBits-1:0] sva_rsp_meta_q;
  logic [ResultBits-1:0]   sva_rsp_payload_q;
  always_ff @(posedge clock) begin
    if (reset) begin
      sva_rsp_hold_q <= 1'b0;
      sva_rsp_tag_q <= '0;
      sva_rsp_meta_q <= '0;
      sva_rsp_payload_q <= '0;
    end else begin
      sva_rsp_hold_q <= rsp_valid && !rsp_ready;
      sva_rsp_tag_q <= rsp_tag;
      sva_rsp_meta_q <= rsp_metadata;
      sva_rsp_payload_q <= rsp_payload;
    end
  end
  wire sva_fp_owner = has_spec_entry && !has_auth_entry && valu_active
      && valu_active_tag == q[auth_idx].tag && !valu_rsp_valid;
  wire sva_rsp_stable = rsp_valid && (rsp_tag == sva_rsp_tag_q)
      && (rsp_metadata == sva_rsp_meta_q) && (rsp_payload == sva_rsp_payload_q);
`endif
  `RAPT_SVA(clock, reset, VPU_VIQ_PTR_ORDER,
            occ_q <= 3'(Entries) && (auth_cnt_q + spec_cnt_q) == occ_q)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VIQ_LAUNCH_OWNER, valu_issue_valid || vlsu_issue_valid,
                  has_auth_entry || direct_auth_launch || preview_fire)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VIQ_PENDING_FP, fp_pending, sva_fp_owner)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VIQ_RSP_HOLD, sva_rsp_hold_q, sva_rsp_stable)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VIQ_NO_DUAL_LAUNCH, 1'b1,
                  !(valu_launch_fire && vlsu_launch_fire))
endmodule
