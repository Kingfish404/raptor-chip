`include "rapt_sva.svh"

// Standalone, head-authorized vector engine composing:
// - rapt_vpu_viq        : 1..4-entry speculative VIQ, head authorization, fast-commit
// - rapt_vpu_scoreboard : 32-bit VRF scoreboard & row-level chaining tracker
// - rapt_vpu_valu       : VALU / FP / Row-SIMD / elementwise execution & host port
// - rapt_vpu_vlsu       : Independent VLSU memory pipeline
// - rapt_vpu_vrf_arb    : Dual-pipe 1R1W bank arbiter with 1-entry write skid
// - rapt_vpu_vrf        : Dual-bank 1R1W SRAM VRF
// - rapt_vpu_csr        : Single-owner architectural vector CSRs
module rapt_vpu #(
    parameter bit ScalarFpAtHead = 0,
    parameter bit FastHandshake = 0,
    parameter bit FastResponse = FastHandshake,
    parameter int ViqEntries = 1,
    parameter bit Chaining = 0,
    parameter int RobBits = 6,
    parameter int GenerationBits = 4,
    parameter int MetadataBits = 64,
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int MemBits = 64,
    parameter int SizeBits = MemBits == 128 ? 3 : 2,
    parameter int TagBits = RobBits + GenerationBits,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit OptimizeOperandReads = 1,
    parameter bit CachePredicate = 1,
    parameter bit ShareIntFpConverters = 1,
    parameter bit PackLogic = 1,
    parameter bit RowGather = 1,
    parameter bit SegTranspose = 1,
    parameter bit Zvbb = 0,
    parameter bit Zvfhmin = 0,
    parameter bit Zvkt = 0,
    parameter bit MisalignedMemory = 0,
    parameter int AddrBits = $clog2(32 * VLEN / 8)
) (
    input  rapt_pkg::sram_ctrl_t       sram_ctrl_i,
    input  logic                       clock,
    input  logic                       reset,
    input  logic                       vector_enabled,
    input  logic                       retire_cfg_valid,
    input  logic [$clog2(VLEN)+9:0]    retire_cfg,
    output logic [$clog2(VLEN)+9:0]    arch_cfg,
    input  logic                       cmd_valid,
    output logic                       cmd_ready,
    output logic                       cmd_space,
    input  logic [TagBits-1:0]         cmd_tag,
    input  logic [MetadataBits-1:0]    cmd_metadata,
    input  logic [31:0]                cmd_insn,
    input  logic [XLEN-1:0]            cmd_rs1,
    input  logic [XLEN-1:0]            cmd_rs2,
    input  logic [63:0]                cmd_frs1,
    input  logic [2:0]                 cmd_frm,
    input  logic                       cmd_fp_enabled,
    input  logic                       authorize_valid,
    output logic                       authorize_ready,
    input  logic [TagBits-1:0]         authorize_tag,
    input  logic                       kill_valid,
    input  logic [TagBits-1:0]         kill_tag,
    input  logic                       flush_spec_valid,
    input  logic                       rewind_valid,
    input  logic [RobBits-1:0]         rewind_owner,
    input  logic [RobBits-1:0]         rewind_head,
    output logic                       authorized,
    output logic                       auth_head_valid,
    output logic [TagBits-1:0]         auth_head_tag,
    output logic                       auth_is_memory,
    output logic [4:0]                 auth_frs1,
    output logic                       cancelled,
    output logic                       kill_blocked,
    output logic                       busy,
    output logic                       post_commit_busy,
    output logic                       fixed_pending,
    output logic [31:0]                vreg_wr_busy,
    output logic [2:0]                 viq_count,
    output logic                       rsp_valid,
    input  logic                       rsp_ready,
    output logic [TagBits-1:0]         rsp_tag,
    output logic [MetadataBits-1:0]    rsp_metadata,
    output logic                       rsp_trap,
    output logic [XLEN-1:0]            rsp_cause,
    output logic [XLEN-1:0]            rsp_tval,
    output logic [4:0]                 rsp_rd,
    output logic [XLEN-1:0]            rsp_result,
    output logic                       rsp_dirty,
    output logic [4:0]                 rsp_fflags,
    output logic                       rsp_fp_dirty,
    output logic                       rsp_fp_write,
    output logic [63:0]                rsp_fp_result,
    output logic                       response_dropped,
    output logic                       mem_valid,
    input  logic                       mem_ready,
    output logic                       mem_write,
    output logic                       mem_probe,
    output logic                       mem_pair_more,
    output logic [XLEN-1:0]            mem_addr,
    output logic [SizeBits-1:0]                 mem_size,
    output logic [MemBits-1:0]                mem_wdata,
    output logic [TagBits-1:0]         mem_tag,
    output logic [$clog2(VLEN):0]      mem_index,
    output logic [2:0]                 mem_field,
    input  logic                       mem_rsp_valid,
    output logic                       mem_rsp_ready,
    input  logic [TagBits-1:0]         mem_rsp_tag,
    input  logic [$clog2(VLEN):0]      mem_rsp_index,
    input  logic [2:0]                 mem_rsp_field,
    input  logic                       mem_rsp_probe,
    input  logic [MemBits-1:0]                mem_rdata,
    input  logic                       mem_retry,
    input  logic                       mem_fault,
    input  logic                       mem_non_idempotent,
    input  logic [XLEN-1:0]            mem_cause,
    input  logic [XLEN-1:0]            mem_tval,
    output logic                       mem_response_dropped,
    input  logic                       host_valid,
    output logic                       host_ready,
    input  logic                       host_write,
    input  logic [AddrBits-1:0]        host_addr,
    input  logic [1:0]                 host_size,
    input  logic [63:0]                host_wdata,
    output logic                       host_rsp_valid,
    input  logic                       host_rsp_ready,
    output logic [63:0]                host_rdata
);
  localparam int IndexBits = $clog2(VLEN) + 1;
  localparam int StartBits = $clog2(VLEN);
  localparam int RowBits   = $clog2(32 * VLEN / BankBits / Banks);
  localparam bit DualPipe  = ViqEntries > 1;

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

  // Architectural CSR outputs (names preserved for Difftest & trace observation).
  logic [XLEN-1:0] vtype, vl;
  logic [StartBits-1:0] vstart;
  logic [1:0] vxrm;
  /* verilator lint_off UNUSEDSIGNAL */
  logic vxsat, unused_cfg_illegal;
  /* verilator lint_on UNUSEDSIGNAL */
  logic csr_dirty, csr_illegal;
  logic [XLEN-1:0] cfg_result, csr_rdata;

  // VIQ / Scoreboard / VALU / VLSU interconnect
  logic viq_busy, host_pending;
  logic valu_issue_valid, valu_issue_ready, vlsu_issue_valid, vlsu_issue_ready;
  logic [TagBits-1:0] issue_tag;
  logic [MetadataBits-1:0] issue_metadata;
  logic [31:0] issue_insn;
  logic [XLEN-1:0] issue_rs1, issue_rs2;
  logic [63:0] issue_frs1;
  logic [2:0] issue_frm;
  logic issue_fp_enabled, issue_fast_committed;
  logic issue_snap_enabled, issue_snap_vill;
  logic [7:0] issue_snap_vtype_low;
  logic [IndexBits-1:0] issue_snap_vl;
  logic [StartBits-1:0] issue_snap_vstart;
  logic [1:0] issue_snap_vxrm;
  logic issue_chain_wr, issue_chain_rd, issue_changes_csr;
  logic [31:0] issue_wr_mask, issue_rd_mask, viq_auth_wr_mask;
  logic cand_valid, cand_is_mem, cand_serial, cand_chain_ok, cand_uses_v0, sb_can_launch;
  logic [31:0] cand_wr_mask, cand_rd_mask;

  logic valu_active, valu_changes_csr, valu_done_now;
  logic fast_fixed_active, fast_fixed_done;
  logic valu_rsp_valid, valu_rsp_ready;
  logic [TagBits-1:0] valu_active_tag, valu_rsp_tag;
  logic [MetadataBits-1:0] valu_rsp_meta;
  result_t valu_rsp_payload, response;
  logic valu_csr_enabled, valu_cfg_valid, valu_cfg_max, valu_cfg_keep;
  logic valu_csr_valid, valu_csr_write, valu_exec_csr, valu_exec_saturated, valu_csr_busy;
  logic [11:0] valu_csr_addr;
  logic [XLEN-1:0] valu_cfg_type, valu_cfg_avl, valu_csr_wdata;
  logic [4:0] valu_sb_rd_reg, valu_sb_wr_reg, valu_row_wr_reg;
  logic valu_row_wr_done, valu_urgent, valu_rsp_needs_wr, valu_rsp_needs_rd;

  logic vlsu_busy, vlsu_done_valid, vlsu_done_trap, vlsu_done_update, vlsu_done_fof;
  logic vlsu_rsp_valid, vlsu_rsp_ready, vlsu_changes_csr_q;
  logic [TagBits-1:0] vlsu_done_tag, vlsu_meta_tag_q;
  logic [MetadataBits-1:0] vlsu_meta_q;
  logic [XLEN-1:0] vlsu_done_cause, vlsu_done_tval, vlsu_done_vl;
  logic [StartBits-1:0] vlsu_done_vstart;
  logic [4:0] vlsu_sb_rd_reg, vlsu_sb_wr_reg;
  logic [31:0] vlsu_row_wr_done_mask, vlsu_row_rd_done_mask;

  logic sb_valu_rd_blocked, sb_valu_wr_blocked, sb_vlsu_rd_blocked, sb_vlsu_wr_blocked;
  /* verilator lint_off UNUSEDSIGNAL */
  logic sb_valu_active, sb_vlsu_active, sb_vlsu_older;
  logic [3:0] sb_valu_done_row, sb_vlsu_done_row;
  /* verilator lint_on UNUSEDSIGNAL */

  // VRF arbiter signals
  logic [Banks-1:0] valu_vrf_rd_valid, valu_vrf_rd_ready, valu_vrf_rsp_valid, valu_vrf_rsp_ready;
  logic [Banks-1:0] valu_vrf_wr_valid, valu_vrf_wr_ready;
  logic [Banks-1:0][RowBits-1:0] valu_vrf_rd_row, valu_vrf_wr_row;
  logic [Banks-1:0][BankBits-1:0] valu_vrf_rsp_rdata, valu_vrf_wr_wdata;
  logic [Banks-1:0][BankBits/8-1:0] valu_vrf_wr_be;

  logic [Banks-1:0] vlsu_vrf_rd_valid, vlsu_vrf_rd_ready, vlsu_vrf_rsp_valid, vlsu_vrf_rsp_ready;
  logic [Banks-1:0] vlsu_vrf_wr_valid, vlsu_vrf_wr_ready;
  logic [Banks-1:0][RowBits-1:0] vlsu_vrf_rd_row, vlsu_vrf_wr_row;
  logic [Banks-1:0][BankBits-1:0] vlsu_vrf_rsp_rdata, vlsu_vrf_wr_wdata;
  logic [Banks-1:0][BankBits/8-1:0] vlsu_vrf_wr_be;
  logic vlsu_wr_skid_busy;

  logic [Banks-1:0] vrf_rd_valid, vrf_rd_ready, vrf_rsp_valid, vrf_rsp_ready;
  logic [Banks-1:0] vrf_wr_valid, vrf_wr_ready;
  logic [Banks-1:0][RowBits-1:0] vrf_rd_row, vrf_wr_row;
  logic [Banks-1:0][BankBits-1:0] vrf_rsp_rdata, vrf_wr_wdata;
  logic [Banks-1:0][BankBits/8-1:0] vrf_wr_be;

  logic fp_pending, fp_cancel;
  wire valu_launch_fire = valu_issue_valid && valu_issue_ready;
  wire vlsu_launch_fire = vlsu_issue_valid && vlsu_issue_ready;

  assign busy = !reset && (viq_busy || host_pending);
  assign {rsp_trap, rsp_cause, rsp_tval, rsp_rd, rsp_result, rsp_dirty, rsp_fflags, rsp_fp_dirty,
          rsp_fp_write, rsp_fp_result} = response;

  // VLSU CSR update fires once when VLSU completes and u_csr is free; hold
  // response steady if rsp_ready backpressures so VPU_VIQ_RSP_HOLD holds.
  logic vlsu_rsp_hold_q;
  result_t vlsu_rsp_pkt_q;
  // A single-entry VIQ cannot have a VALU operation alongside a VLSU
  // response. Configuration retirement still has priority on the CSR port.
  wire csr_reserved = DualPipe ? valu_csr_busy : retire_cfg_valid;
  // A younger fault must not publish vstart or return its trap until all
  // older sticky updates are visible. Never interlock the older memory pipe.
  wire wait_fixed_trap = vlsu_done_trap && fast_fixed_active && !sb_vlsu_older;
  wire vlsu_csr_take = vlsu_done_valid && !vlsu_rsp_hold_q && !csr_reserved && !wait_fixed_trap;
  wire vlsu_exec_csr = vlsu_csr_take && vlsu_done_update;
  wire result_t vlsu_result_live = '{
      trap: vlsu_done_trap,
      cause: vlsu_done_cause,
      tval: vlsu_done_tval,
      rd: 5'd0,
      value: '0,
      dirty: vlsu_exec_csr && vector_enabled && !reset,
      fflags: 5'd0,
      fp_dirty: 1'b0,
      fp_write: 1'b0,
      fp_value: 64'd0
  };
  assign vlsu_rsp_valid = vlsu_rsp_hold_q || vlsu_csr_take;
  wire vlsu_done_fire = vlsu_rsp_valid && vlsu_rsp_ready;
  wire result_t vlsu_result_pkt = vlsu_rsp_hold_q ? vlsu_rsp_pkt_q : vlsu_result_live;

  always_ff @(posedge clock) begin
    if (reset) begin
      vlsu_rsp_hold_q <= 1'b0;
      vlsu_rsp_pkt_q <= '0;
      vlsu_meta_q <= '0;
      vlsu_meta_tag_q <= '0;
      vlsu_changes_csr_q <= 1'b0;
    end else begin
      if (vlsu_done_fire) begin
        vlsu_rsp_hold_q <= 1'b0;
      end else if (vlsu_csr_take) begin
        vlsu_rsp_hold_q <= 1'b1;
        vlsu_rsp_pkt_q <= vlsu_result_live;
      end
      if (vlsu_launch_fire) begin
        vlsu_meta_q <= issue_metadata;
        vlsu_meta_tag_q <= issue_tag;
        vlsu_changes_csr_q <= issue_changes_csr;
      end
    end
  end

  // ---- 1..4-entry VIQ ----
  rapt_vpu_viq #(
      .Entries(ViqEntries),
      .RobBits(RobBits),
      .GenerationBits(GenerationBits),
      .TagBits(TagBits),
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .MetadataBits(MetadataBits),
      .ScalarFpAtHead(ScalarFpAtHead),
      .FastHandshake(FastHandshake),
      .FastResponse(FastResponse),
      .Zvbb(Zvbb),
      .AllowFastCommit(DualPipe),
      .PreviewFp(DualPipe && ScalarFpAtHead && Chaining && VLEN == 128
          && BankBits == 64 && Banks == 2),
      .IndexBits(IndexBits),
      .StartBits(StartBits),
      .ResultBits($bits(result_t))
  ) u_viq (
      .clock(clock),
      .reset(reset),
      .vector_enabled(vector_enabled),
      .retire_cfg_valid(retire_cfg_valid),
      .retire_cfg(retire_cfg),
      .arch_vtype(vtype),
      .arch_vl(vl),
      .arch_vstart(vstart),
      .arch_vxrm(vxrm),
      .live_frs1(cmd_frs1),
      .live_frm(cmd_frm),
      .live_fp_enabled(cmd_fp_enabled),
      .cmd_valid(cmd_valid),
      .cmd_ready(cmd_ready),
      .cmd_space(cmd_space),
      .cmd_tag(cmd_tag),
      .cmd_metadata(cmd_metadata),
      .cmd_insn(cmd_insn),
      .cmd_rs1(cmd_rs1),
      .cmd_rs2(cmd_rs2),
      .cmd_frs1(cmd_frs1),
      .cmd_frm(cmd_frm),
      .cmd_fp_enabled(cmd_fp_enabled),
      .host_block(host_pending || host_valid),
      .authorize_valid(authorize_valid),
      .head_safe(1'b1),
      .authorize_ready(authorize_ready),
      .authorize_tag(authorize_tag),
      .auth_head_valid(auth_head_valid),
      .auth_head_tag(auth_head_tag),
      .auth_is_memory(auth_is_memory),
      .auth_frs1(auth_frs1),
      .authorized(authorized),
      .kill_valid(kill_valid),
      .kill_tag(kill_tag),
      .flush_spec_valid(flush_spec_valid),
      .rewind_valid(rewind_valid),
      .rewind_owner(rewind_owner),
      .rewind_head(rewind_head),
      .cancelled(cancelled),
      .kill_blocked(kill_blocked),
      .valu_active(valu_active),
      .vlsu_active(vlsu_busy),
      .valu_changes_csr(valu_changes_csr),
      .fast_fixed_done(fast_fixed_done),
      .fixed_pending(fixed_pending),
      .vlsu_changes_csr(vlsu_busy && vlsu_changes_csr_q),
      .valu_active_tag(valu_active_tag),
      .vlsu_active_tag(vlsu_meta_tag_q),
      .sb_can_launch(sb_can_launch),
      .viq_auth_wr_mask(viq_auth_wr_mask),
      .cand_valid(cand_valid),
      .cand_is_mem(cand_is_mem),
      .cand_serial(cand_serial),
      .cand_chain_ok(cand_chain_ok),
      .cand_uses_v0(cand_uses_v0),
      .cand_wr_mask(cand_wr_mask),
      .cand_rd_mask(cand_rd_mask),
      .fp_pending(fp_pending),
      .fp_cancel(fp_cancel),
      .valu_issue_valid(valu_issue_valid),
      .valu_issue_ready(valu_issue_ready),
      .vlsu_issue_valid(vlsu_issue_valid),
      .vlsu_issue_ready(vlsu_issue_ready),
      .issue_tag(issue_tag),
      .issue_metadata(issue_metadata),
      .issue_insn(issue_insn),
      .issue_rs1(issue_rs1),
      .issue_rs2(issue_rs2),
      .issue_frs1(issue_frs1),
      .issue_frm(issue_frm),
      .issue_fp_enabled(issue_fp_enabled),
      .issue_fast_committed(issue_fast_committed),
      .issue_snap_enabled(issue_snap_enabled),
      .issue_snap_vill(issue_snap_vill),
      .issue_snap_vtype_low(issue_snap_vtype_low),
      .issue_snap_vl(issue_snap_vl),
      .issue_snap_vstart(issue_snap_vstart),
      .issue_snap_vxrm(issue_snap_vxrm),
      .issue_chain_wr(issue_chain_wr),
      .issue_chain_rd(issue_chain_rd),
      .issue_wr_mask(issue_wr_mask),
      .issue_rd_mask(issue_rd_mask),
      .issue_changes_csr(issue_changes_csr),
      .valu_rsp_valid(valu_rsp_valid),
      .valu_rsp_ready(valu_rsp_ready),
      .valu_rsp_tag(valu_rsp_tag),
      .valu_rsp_metadata(valu_rsp_meta),
      .valu_rsp_payload(valu_rsp_payload),
      .vlsu_rsp_valid(vlsu_rsp_valid),
      .vlsu_rsp_ready(vlsu_rsp_ready),
      .vlsu_rsp_tag(vlsu_done_tag),
      .vlsu_rsp_metadata(vlsu_meta_q),
      .vlsu_rsp_payload(vlsu_result_pkt),
      .rsp_valid(rsp_valid),
      .rsp_ready(rsp_ready),
      .rsp_tag(rsp_tag),
      .rsp_metadata(rsp_metadata),
      .rsp_payload(response),
      .response_dropped(response_dropped),
      .busy(viq_busy),
      .post_commit_busy(post_commit_busy),
      .viq_count(viq_count)
  );

  // ---- VRF Scoreboard ----
  rapt_vpu_scoreboard #(
      .Enable(DualPipe),
      .Chaining(Chaining && DualPipe)
  ) u_scoreboard (
      .clock(clock),
      .reset(reset),
      .viq_auth_wr_mask(viq_auth_wr_mask),
      .cand_valid(cand_valid),
      .cand_is_mem(cand_is_mem),
      .cand_serial(cand_serial),
      .cand_chain_ok(cand_chain_ok),
      .cand_uses_v0(cand_uses_v0),
      .cand_wr_mask(cand_wr_mask),
      .cand_rd_mask(cand_rd_mask),
      .cand_can_launch(sb_can_launch),
      .valu_speculative(fp_pending),
      .valu_launch(valu_launch_fire),
      .valu_launch_chain_wr(issue_chain_wr),
      .valu_launch_vd(issue_insn[11:7]),
      .valu_launch_wr_mask(issue_wr_mask),
      .valu_launch_rd_mask(issue_rd_mask),
      .valu_row_wr_done(valu_row_wr_done),
      .valu_row_wr_reg(valu_row_wr_reg),
      .valu_done(valu_done_now),
      .vlsu_launch(vlsu_launch_fire),
      .vlsu_launch_chain_wr(issue_chain_wr),
      .vlsu_launch_chain_rd(issue_chain_rd),
      .vlsu_launch_vd(issue_insn[11:7]),
      .vlsu_launch_wr_mask(issue_wr_mask),
      .vlsu_launch_rd_mask(issue_rd_mask),
      .vlsu_row_wr_done_mask(vlsu_row_wr_done_mask),
      .vlsu_row_rd_done_mask(vlsu_row_rd_done_mask),
      .vlsu_done(vlsu_done_fire),
      .valu_rd_reg(valu_sb_rd_reg),
      .valu_wr_reg(valu_sb_wr_reg),
      .valu_rd_blocked(sb_valu_rd_blocked),
      .valu_wr_blocked(sb_valu_wr_blocked),
      .vlsu_rd_reg(vlsu_sb_rd_reg),
      .vlsu_wr_reg(vlsu_sb_wr_reg),
      .vlsu_rd_blocked(sb_vlsu_rd_blocked),
      .vlsu_wr_blocked(sb_vlsu_wr_blocked),
      .vreg_wr_busy(vreg_wr_busy),
      .valu_active_o(sb_valu_active),
      .vlsu_active_o(sb_vlsu_active),
      .vlsu_older_o(sb_vlsu_older),
      .valu_done_row_o(sb_valu_done_row),
      .vlsu_done_row_o(sb_vlsu_done_row)
  );

  // ---- VALU / General Vector Execution Pipeline ----
  rapt_vpu_valu #(
      .ScalarFpAtHead(ScalarFpAtHead),
      .DualPipe(DualPipe),
      .TagBits(TagBits),
      .MetadataBits(MetadataBits),
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .OptimizeOperandReads(OptimizeOperandReads),
      .CachePredicate(CachePredicate),
      .ShareIntFpConverters(ShareIntFpConverters),
      .PackLogic(PackLogic),
      .RowGather(RowGather),
      .Zvbb(Zvbb),
      .Zvfhmin(Zvfhmin),
      .Zvkt(Zvkt),
      .AddrBits(AddrBits),
      .IndexBits(IndexBits),
      .StartBits(StartBits),
      .RowBits(RowBits),
      .ResultBits($bits(result_t))
  ) u_valu (
      .clock(clock),
      .reset(reset),
      .kill_valid(kill_valid),
      .fp_pending(fp_pending),
      .fp_cancel(fp_cancel),
      .viq_busy(viq_busy),
      .vlsu_busy(vlsu_busy),
      .retire_cfg_valid(retire_cfg_valid),
      .live_frs1(cmd_frs1),
      .live_frm(cmd_frm),
      .live_fp_enabled(cmd_fp_enabled),
      .issue_valid(valu_issue_valid),
      .issue_ready(valu_issue_ready),
      .issue_tag(issue_tag),
      .issue_metadata(issue_metadata),
      .issue_insn(issue_insn),
      .issue_rs1(issue_rs1),
      .issue_rs2(issue_rs2),
      .issue_frs1(issue_frs1),
      .issue_frm(issue_frm),
      .issue_fp_enabled(issue_fp_enabled),
      .issue_fast_committed(issue_fast_committed),
      .issue_snap_enabled(issue_snap_enabled),
      .issue_snap_vill(issue_snap_vill),
      .issue_snap_vtype_low(issue_snap_vtype_low),
      .issue_snap_vl(issue_snap_vl),
      .issue_snap_vstart(issue_snap_vstart),
      .issue_snap_vxrm(issue_snap_vxrm),
      .issue_changes_csr(issue_changes_csr),
      .active(valu_active),
      .changes_csr(valu_changes_csr),
      .fast_fixed_active(fast_fixed_active),
      .fast_fixed_done(fast_fixed_done),
      .active_tag(valu_active_tag),
      .done_now(valu_done_now),
      .rsp_valid(valu_rsp_valid),
      .rsp_ready(valu_rsp_ready),
      .rsp_tag(valu_rsp_tag),
      .rsp_metadata(valu_rsp_meta),
      .rsp_payload(valu_rsp_payload),
      .csr_enabled(valu_csr_enabled),
      .cfg_valid(valu_cfg_valid),
      .cfg_vtype(valu_cfg_type),
      .cfg_avl(valu_cfg_avl),
      .cfg_avl_max(valu_cfg_max),
      .cfg_keep_vl(valu_cfg_keep),
      .cfg_result(cfg_result),
      .csr_valid(valu_csr_valid),
      .csr_addr(valu_csr_addr),
      .csr_write(valu_csr_write),
      .csr_wdata(valu_csr_wdata),
      .csr_rdata(csr_rdata),
      .csr_illegal(csr_illegal),
      .exec_csr(valu_exec_csr),
      .exec_saturated(valu_exec_saturated),
      .csr_busy_o(valu_csr_busy),
      .csr_dirty(csr_dirty),
      .sb_rd_reg(valu_sb_rd_reg),
      .sb_wr_reg(valu_sb_wr_reg),
      .sb_rd_blocked(sb_valu_rd_blocked),
      .sb_wr_blocked(sb_valu_wr_blocked),
      .sb_vlsu_older(sb_vlsu_older),
      .row_wr_done(valu_row_wr_done),
      .row_wr_reg(valu_row_wr_reg),
      .vrf_urgent(valu_urgent),
      .vrf_rsp_needs_wr(valu_rsp_needs_wr),
      .vrf_rsp_needs_rd(valu_rsp_needs_rd),
      .vrf_rd_valid(valu_vrf_rd_valid),
      .vrf_rd_ready(valu_vrf_rd_ready),
      .vrf_rd_row(valu_vrf_rd_row),
      .vrf_rsp_valid(valu_vrf_rsp_valid),
      .vrf_rsp_ready(valu_vrf_rsp_ready),
      .vrf_rsp_rdata(valu_vrf_rsp_rdata),
      .vrf_wr_valid(valu_vrf_wr_valid),
      .vrf_wr_ready(valu_vrf_wr_ready),
      .vrf_wr_row(valu_vrf_wr_row),
      .vrf_wr_wdata(valu_vrf_wr_wdata),
      .vrf_wr_be(valu_vrf_wr_be),
      .vrf_snoop_valid(vrf_wr_valid & vrf_wr_ready),
      .vrf_snoop_row(vrf_wr_row),
      .vrf_snoop_wdata(vrf_wr_wdata),
      .vrf_snoop_be(vrf_wr_be),
      .host_valid(host_valid),
      .host_ready(host_ready),
      .host_pending(host_pending),
      .host_write(host_write),
      .host_addr(host_addr),
      .host_size(host_size),
      .host_wdata(host_wdata),
      .host_rsp_valid(host_rsp_valid),
      .host_rsp_ready(host_rsp_ready),
      .host_rdata(host_rdata)
  );

  // ---- Independent VLSU Pipeline ----
  wire [XLEN-1:0] vlsu_cmd_vtype = {issue_snap_vill, {(XLEN - 9) {1'b0}}, issue_snap_vtype_low};
  rapt_vpu_vlsu #(
      .MemBits(MemBits),
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .TagBits(TagBits),
      .BankBits(BankBits),
      .Banks(Banks),
      .MisalignedMemory(MisalignedMemory),
      .EnableChaining(DualPipe && Chaining),
      .SegTranspose(SegTranspose),
      .AddrBits(AddrBits),
      .IndexBits(IndexBits),
      .RowBits(RowBits)
  ) u_vlsu (
      .clock(clock),
      .reset(reset),
      .cmd_valid(vlsu_issue_valid),
      .cmd_ready(vlsu_issue_ready),
      .cmd_insn(issue_insn),
      .cmd_tag(issue_tag),
      .cmd_base(issue_rs1),
      .cmd_stride(issue_rs2),
      .cmd_vtype(vlsu_cmd_vtype),
      .cmd_vl(XLEN'(issue_snap_vl)),
      .cmd_vstart(issue_snap_vstart),
      .done_valid(vlsu_done_valid),
      .done_ready(vlsu_done_fire),
      .done_tag(vlsu_done_tag),
      .done_trap(vlsu_done_trap),
      .done_update(vlsu_done_update),
      .done_fof(vlsu_done_fof),
      .done_cause(vlsu_done_cause),
      .done_tval(vlsu_done_tval),
      .done_vl(vlsu_done_vl),
      .done_vstart(vlsu_done_vstart),
      .busy(vlsu_busy),
      .sb_rd_reg(vlsu_sb_rd_reg),
      .sb_wr_reg(vlsu_sb_wr_reg),
      .sb_rd_blocked(sb_vlsu_rd_blocked),
      .sb_wr_blocked(sb_vlsu_wr_blocked),
      .row_wr_done_mask(vlsu_row_wr_done_mask),
      .row_rd_done_mask(vlsu_row_rd_done_mask),
      .vrf_rd_valid(vlsu_vrf_rd_valid),
      .vrf_rd_ready(vlsu_vrf_rd_ready),
      .vrf_rd_row(vlsu_vrf_rd_row),
      .vrf_rsp_valid(vlsu_vrf_rsp_valid),
      .vrf_rsp_ready(vlsu_vrf_rsp_ready),
      .vrf_rsp_rdata(vlsu_vrf_rsp_rdata),
      .vrf_wr_valid(vlsu_vrf_wr_valid),
      .vrf_wr_ready(vlsu_vrf_wr_ready),
      .vrf_wr_row(vlsu_vrf_wr_row),
      .vrf_wr_wdata(vlsu_vrf_wr_wdata),
      .vrf_wr_be(vlsu_vrf_wr_be),
      // A narrow load uses one bank. With the VALU idle the final beat
      // drains unconditionally on this edge. Keep the paired path registered.
      .vrf_wr_skid_busy(vlsu_wr_skid_busy && (MemBits == 128 || valu_active)),
      .mem_valid(mem_valid),
      .mem_ready(mem_ready),
      .mem_write(mem_write),
      .mem_probe(mem_probe),
      .mem_pair_more(mem_pair_more),
      .mem_addr(mem_addr),
      .mem_size(mem_size),
      .mem_wdata(mem_wdata),
      .mem_tag(mem_tag),
      .mem_index(mem_index),
      .mem_field(mem_field),
      .mem_rsp_valid(mem_rsp_valid),
      .mem_rsp_ready(mem_rsp_ready),
      .mem_rsp_tag(mem_rsp_tag),
      .mem_rsp_index(mem_rsp_index),
      .mem_rsp_field(mem_rsp_field),
      .mem_rsp_probe(mem_rsp_probe),
      .mem_rdata(mem_rdata),
      .mem_retry(mem_retry),
      .mem_fault(mem_fault),
      .mem_non_idempotent(mem_non_idempotent),
      .mem_cause(mem_cause),
      .mem_tval(mem_tval),
      .mem_response_dropped(mem_response_dropped)
  );

  // ---- Dual-Pipe 1R1W VRF Arbiter & SRAM ----
  rapt_vpu_vrf_arb #(
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .RowBits(RowBits),
      .EnableDualPipe(DualPipe)
  ) u_vrf_arb (
      .clock(clock),
      .reset(reset),
      .valu_urgent(valu_urgent),
      .valu_rsp_needs_wr(valu_rsp_needs_wr),
      .valu_rsp_needs_rd(valu_rsp_needs_rd),
      .valu_rd_valid(valu_vrf_rd_valid),
      .valu_rd_ready(valu_vrf_rd_ready),
      .valu_rd_row(valu_vrf_rd_row),
      .valu_rsp_valid(valu_vrf_rsp_valid),
      .valu_rsp_ready(valu_vrf_rsp_ready),
      .valu_rsp_rdata(valu_vrf_rsp_rdata),
      .valu_wr_valid(valu_vrf_wr_valid),
      .valu_wr_ready(valu_vrf_wr_ready),
      .valu_wr_row(valu_vrf_wr_row),
      .valu_wr_wdata(valu_vrf_wr_wdata),
      .valu_wr_be(valu_vrf_wr_be),
      .vlsu_rd_valid(vlsu_vrf_rd_valid),
      .vlsu_rd_ready(vlsu_vrf_rd_ready),
      .vlsu_rd_row(vlsu_vrf_rd_row),
      .vlsu_rsp_valid(vlsu_vrf_rsp_valid),
      .vlsu_rsp_ready(vlsu_vrf_rsp_ready),
      .vlsu_rsp_rdata(vlsu_vrf_rsp_rdata),
      .vlsu_wr_valid(vlsu_vrf_wr_valid),
      .vlsu_wr_ready(vlsu_vrf_wr_ready),
      .vlsu_wr_row(vlsu_vrf_wr_row),
      .vlsu_wr_wdata(vlsu_vrf_wr_wdata),
      .vlsu_wr_be(vlsu_vrf_wr_be),
      .vlsu_wr_skid_busy(vlsu_wr_skid_busy),
      .vrf_rd_valid(vrf_rd_valid),
      .vrf_rd_ready(vrf_rd_ready),
      .vrf_rd_row(vrf_rd_row),
      .vrf_rsp_valid(vrf_rsp_valid),
      .vrf_rsp_ready(vrf_rsp_ready),
      .vrf_rsp_rdata(vrf_rsp_rdata),
      .vrf_wr_valid(vrf_wr_valid),
      .vrf_wr_ready(vrf_wr_ready),
      .vrf_wr_row(vrf_wr_row),
      .vrf_wr_wdata(vrf_wr_wdata),
      .vrf_wr_be(vrf_wr_be)
  );

  rapt_vpu_vrf #(
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .PreArbitrated(DualPipe)
  ) u_vrf (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .rd_valid(vrf_rd_valid),
      .rd_ready(vrf_rd_ready),
      .rd_row(vrf_rd_row),
      .rsp_valid(vrf_rsp_valid),
      .rsp_ready(vrf_rsp_ready),
      .rsp_rdata(vrf_rsp_rdata),
      .wr_valid(vrf_wr_valid),
      .wr_ready(vrf_wr_ready),
      .wr_row(vrf_wr_row),
      .wr_wdata(vrf_wr_wdata),
      .wr_be(vrf_wr_be)
  );

  // ---- Shared Architectural Vector CSRs ----
  rapt_vpu_csr #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN)
  ) u_csr (
      .clock(clock),
      .reset(reset),
      .vector_enabled(vlsu_exec_csr ? vector_enabled : valu_csr_enabled),
      .retire_cfg_valid(retire_cfg_valid),
      .retire_cfg(retire_cfg),
      .cfg_valid(valu_cfg_valid),
      .cfg_vtype(valu_cfg_type),
      .cfg_avl(valu_cfg_avl),
      .cfg_avl_max(valu_cfg_max),
      .cfg_keep_vl(valu_cfg_keep),
      .cfg_illegal(unused_cfg_illegal),
      .cfg_result(cfg_result),
      .csr_valid(valu_csr_valid),
      .csr_addr(valu_csr_addr),
      .csr_write(valu_csr_write),
      .csr_wdata(valu_csr_wdata),
      .csr_rdata(csr_rdata),
      .csr_illegal(csr_illegal),
      .exec_valid(valu_exec_csr || vlsu_exec_csr),
      .exec_fault(vlsu_exec_csr && vlsu_done_trap),
      .exec_fof(vlsu_exec_csr && vlsu_done_fof),
      .exec_vstart(vlsu_done_vstart),
      .exec_vl(vlsu_done_vl),
      .exec_saturated(valu_exec_saturated),
      .vtype(vtype),
      .vl(vl),
      .vstart(vstart),
      .vxrm(vxrm),
      .vxsat(vxsat),
      .dirty(csr_dirty)
  );
  assign arch_cfg = {vtype[XLEN-1], vtype[7:0], vl[$clog2(VLEN):0]};

  // ---- Top-Level SVAs ----
  `RAPT_SVA_IMPLY(clock, reset, VPU_EXCLUDES_HOST, viq_busy, !host_ready && !host_rsp_valid)
  `RAPT_SVA_IMPLY(clock, reset, VPU_MEMORY_AUTHORIZED, mem_valid, vlsu_busy)
  `RAPT_SVA_IMPLY(clock, reset, VPU_NARROW_LOAD_DRAIN,
                  MemBits == 64 && vlsu_done_valid && vlsu_wr_skid_busy,
                  (&vlsu_vrf_wr_ready) && !(|vlsu_vrf_wr_valid))
  `RAPT_SVA_IMPLY(clock, reset, VPU_VALU_RESPONSE_OWNED, valu_rsp_valid, valu_active)
  `RAPT_SVA_IMPLY(clock, reset, VPU_VLSU_RESPONSE_OWNED, vlsu_rsp_valid, vlsu_busy)
  `RAPT_SVA_IMPLY(clock, reset, VPU_CSR_RESERVATION, vlsu_done_valid, csr_reserved == valu_csr_busy)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FPR_COMPLETION_KIND, rsp_valid && rsp_fp_write,
                  !rsp_trap && rsp_fp_dirty && rsp_result == 0)
endmodule
