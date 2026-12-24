`include "rapt_sva.svh"

// Formal verification of W5-1/W5-2 VPU VIQ, Scoreboard, and VRF Arbiter:
//   1. RAW / WAW / WAR register ordering under 2/4-entry VIQ + Chaining={0,1}
//   2. Speculative kill / rewind / flush cancellation never launches or writes VRF
//   3. Zero VRF same-address RW collisions and lossless write-skid arbitration
//   4. Older-pipe deadlock freedom and bounded skid drain
//   5. Non-vacuous covers proving concurrent VLSU+VALU row-level chaining fires
module formal_vpu_viq_chaining #(
    parameter int XLEN = 64,
    parameter int Entries = 4,
    parameter bit Chaining = 1'b1
) (
    input logic        clock,
    input logic        reset,
    // Symbolic instruction stream (real RVV encodings constructed below)
    input logic        cmd_valid_in,
    input logic [2:0]  cmd_kind,
    input logic [2:0]  cmd_vd_grp,
    input logic [2:0]  cmd_vs2_grp,
    input logic [2:0]  cmd_vs1_grp,
    input logic        cmd_masked,
    input logic [4:0]  cmd_tag_in,
    // ROB authorization & speculative cancellation
    input logic        auth_req_in,
    input logic        kill_valid_in,
    input logic [4:0]  kill_tag_in,
    input logic        flush_spec_in,
    input logic        rewind_valid_in,
    input logic [2:0]  rewind_owner_in,
    input logic [2:0]  rewind_head_in,
    input logic        rsp_ready_in,
    // Abstract engine symbolic progress
    input logic        valu_step_rd,
    input logic        valu_step_wr,
    input logic        valu_finish_req,
    input logic        valu_urgent_in,
    input logic        valu_rsp_needs_wr_in,
    input logic        valu_rsp_needs_rd_in,
    input logic        vlsu_step_rd,
    input logic        vlsu_step_wr,
    input logic        vlsu_finish_req
);
  localparam int RobBits = 3;
  localparam int GenBits = 2;
  localparam int TagBits = RobBits + GenBits;
  localparam int VLEN = 128;
  localparam int ELEN = 64;
  localparam int BankBits = 64;
  localparam int Banks = 2;
  localparam int RowBits = 5;
  localparam int MetaBits = 4;
  localparam int IndexBits = $clog2(VLEN) + 1;
  localparam int StartBits = $clog2(VLEN);
  localparam int ResultBits = 80;

  // Fixed architectural CSR configuration: e32, m4 (vl = 16 => 4 rows/group).
  localparam logic [XLEN-1:0] ArchVtype = XLEN'(18);  // SEW=32, LMUL=4
  localparam logic [XLEN-1:0] ArchVl    = XLEN'(16);

  // Construct legal LMUL=4-aligned register indices (v0, v4, v8, v12, v16, v20, v24, v28).
  wire [4:0] enc_vd  = {cmd_vd_grp, 2'b00};
  wire [4:0] enc_vs2 = {cmd_vs2_grp, 2'b00};
  wire [4:0] enc_vs1 = {cmd_vs1_grp, 2'b00};
  wire       vm_bit  = !cmd_masked;

  // Real RVV instruction encodings:
  //   0: vadd.vv vd, vs2, vs1 [, v0.t]  (fast-commit, chain_ok, chain_wr)
  //   1: vxor.vv vd, vs2, vs1 [, v0.t]  (fast-commit, chain_ok, chain_wr)
  //   2: vle32.v vd, (x1) [, v0.t]      (VLSU load, chain_ok, chain_wr)
  //   3: vse32.v vs3, (x1) [, v0.t]     (VLSU store, chain_ok, chain_rd)
  //   4: vmul.vv vd, vs2, vs1           (chain_ok, chain_wr)
  //   5: vsetvli x0, x0, e32, m4        (serial CSR op)
  //   6: vsaddu.vv vd, vs2, vs1         (fast fixed-point)
  logic [31:0] enc_insn;
  always_comb begin
    case (cmd_kind)
      3'd0: enc_insn = {6'h00, vm_bit, enc_vs2, enc_vs1, 3'b000, enc_vd, 7'h57};
      3'd1: enc_insn = {6'h0b, vm_bit, enc_vs2, enc_vs1, 3'b000, enc_vd, 7'h57};
      3'd2: enc_insn = {3'b000, 1'b0, 2'b00, vm_bit, 5'd0, 5'd1, 3'b110, enc_vd, 7'h07};
      3'd3: enc_insn = {3'b000, 1'b0, 2'b00, vm_bit, 5'd0, 5'd1, 3'b110, enc_vd, 7'h27};
      3'd4: enc_insn = {6'h25, 1'b1, enc_vs2, enc_vs1, 3'b010, enc_vd, 7'h57};
      3'd6: enc_insn = {6'h20, vm_bit, enc_vs2, enc_vs1, 3'b000, enc_vd, 7'h57};
      default: enc_insn = {1'b0, 11'h012, 5'd0, 3'b111, 5'd0, 7'h57};
    endcase
  end

  // Track unique in-flight ROB tags so formal assumptions reflect real ROB uniqueness.
  logic [31:0] tag_live_q, tag_auth_q, tag_killed_q;

  wire cmd_ready;
  wire auth_head_valid, auth_is_memory, authorized, cancelled, kill_blocked;
  wire [TagBits-1:0] auth_head_tag;
  wire [4:0] auth_frs1;
  wire authorize_ready;

  wire cand_valid, cand_is_mem, cand_serial, cand_chain_ok, cand_uses_v0;
  wire [31:0] cand_wr_mask, cand_rd_mask, viq_auth_wr_mask;
  wire sb_can_launch;

  wire valu_issue_valid, vlsu_issue_valid;
  logic valu_issue_ready, vlsu_issue_ready;
  wire [TagBits-1:0] issue_tag;
  wire [MetaBits-1:0] issue_metadata;
  wire [31:0] issue_insn;
  wire [XLEN-1:0] issue_rs1, issue_rs2;
  wire [63:0] issue_frs1;
  wire [2:0] issue_frm;
  wire issue_fp_enabled, issue_fast_committed;
  wire issue_snap_enabled, issue_snap_vill;
  wire [7:0] issue_snap_vtype_low;
  wire [IndexBits-1:0] issue_snap_vl;
  wire [StartBits-1:0] issue_snap_vstart;
  wire [1:0] issue_snap_vxrm;
  wire issue_chain_wr, issue_chain_rd, issue_changes_csr;
  wire [31:0] issue_wr_mask, issue_rd_mask;

  wire valu_rsp_ready, vlsu_rsp_ready;
  wire rsp_valid, response_dropped, viq_busy, post_commit_busy;
  wire [TagBits-1:0] rsp_tag;
  wire [MetaBits-1:0] rsp_metadata;
  wire [ResultBits-1:0] rsp_payload;
  wire [2:0] viq_count;

  // Abstract VALU and VLSU execution state
  logic valu_active_q, vlsu_active_q;
  logic valu_fast_q, valu_fixed_q, valu_csr_q, vlsu_csr_q;
  wire valu_fast_done, fixed_pending;
  logic [TagBits-1:0] valu_tag_q, vlsu_tag_q;
  logic [4:0] valu_vd_q, valu_vs2_q, vlsu_vd_q;
  logic [2:0] valu_row_rd_q, valu_row_wr_q;
  logic [2:0] vlsu_row_rd_q, vlsu_row_wr_q;
  logic vlsu_is_store_q, valu_chain_wr_q, vlsu_chain_wr_q, vlsu_chain_rd_q;
  logic [31:0] valu_wr_mask_q, valu_rd_mask_q, vlsu_wr_mask_q, vlsu_rd_mask_q;
  logic valu_rsp_pend_q, vlsu_rsp_pend_q;

  wire valu_launch_fire = valu_issue_valid && valu_issue_ready;
  wire vlsu_launch_fire = vlsu_issue_valid && vlsu_issue_ready;
  assign valu_issue_ready = !valu_active_q;
  assign vlsu_issue_ready = !vlsu_active_q;

  wire cmd_valid = !reset && cmd_valid_in && !tag_live_q[cmd_tag_in] && !tag_auth_q[cmd_tag_in]
      && !tag_killed_q[cmd_tag_in];
  wire authorize_valid = !reset && auth_req_in && auth_head_valid;
  wire [TagBits-1:0] authorize_tag = auth_head_tag;

  rapt_vpu_viq #(
      .Entries(Entries),
      .RobBits(RobBits),
      .GenerationBits(GenBits),
      .TagBits(TagBits),
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .MetadataBits(MetaBits),
      .ScalarFpAtHead(1'b0),
      .FastHandshake(1'b1),
      .FastResponse(1'b1),
      .Zvbb(1'b0),
      .AllowFastCommit(1'b1),
      .IndexBits(IndexBits),
      .StartBits(StartBits),
      .ResultBits(ResultBits)
  ) u_viq (
      .clock(clock),
      .reset(reset),
      .vector_enabled(1'b1),
      .retire_cfg_valid(1'b0),
      .retire_cfg('0),
      .arch_vtype(ArchVtype),
      .arch_vl(ArchVl),
      .arch_vstart('0),
      .arch_vxrm(2'd0),
      .live_frs1(64'd0),
      .live_frm(3'd0),
      .live_fp_enabled(1'b1),
      .cmd_valid(cmd_valid),
      .cmd_ready(cmd_ready),
      .cmd_space(),
      .cmd_tag(cmd_tag_in),
      .cmd_metadata(cmd_tag_in[MetaBits-1:0]),
      .cmd_insn(enc_insn),
      .cmd_rs1(XLEN'(4096)),
      .cmd_rs2('0),
      .cmd_frs1(64'd0),
      .cmd_frm(3'd0),
      .cmd_fp_enabled(1'b1),
      .host_block(1'b0),
      .authorize_valid(authorize_valid),
      .head_safe(1'b1),
      .authorize_ready(authorize_ready),
      .authorize_tag(authorize_tag),
      .auth_head_valid(auth_head_valid),
      .auth_head_tag(auth_head_tag),
      .auth_is_memory(auth_is_memory),
      .auth_frs1(auth_frs1),
      .authorized(authorized),
      .kill_valid(!reset && kill_valid_in),
      .kill_tag(kill_tag_in),
      .flush_spec_valid(!reset && flush_spec_in),
      .rewind_valid(!reset && rewind_valid_in),
      .rewind_owner(rewind_owner_in),
      .rewind_head(rewind_head_in),
      .cancelled(cancelled),
      .kill_blocked(kill_blocked),
      .valu_active(valu_active_q),
      .vlsu_active(vlsu_active_q),
      .valu_changes_csr(valu_active_q && valu_csr_q),
      .fast_fixed_done(valu_fast_done && valu_fixed_q),
      .fixed_pending(fixed_pending),
      .vlsu_changes_csr(vlsu_active_q && vlsu_csr_q),
      .valu_active_tag(valu_tag_q),
      .vlsu_active_tag(vlsu_tag_q),
      .sb_can_launch(sb_can_launch),
      .viq_auth_wr_mask(viq_auth_wr_mask),
      .cand_valid(cand_valid),
      .cand_is_mem(cand_is_mem),
      .cand_serial(cand_serial),
      .cand_chain_ok(cand_chain_ok),
      .cand_uses_v0(cand_uses_v0),
      .cand_wr_mask(cand_wr_mask),
      .cand_rd_mask(cand_rd_mask),
      .fp_pending(),
      .fp_cancel(),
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
      .valu_rsp_valid(valu_rsp_pend_q),
      .valu_rsp_ready(valu_rsp_ready),
      .valu_rsp_tag(valu_tag_q),
      .valu_rsp_metadata(valu_tag_q[MetaBits-1:0]),
      .valu_rsp_payload(ResultBits'(1)),
      .vlsu_rsp_valid(vlsu_rsp_pend_q),
      .vlsu_rsp_ready(vlsu_rsp_ready),
      .vlsu_rsp_tag(vlsu_tag_q),
      .vlsu_rsp_metadata(vlsu_tag_q[MetaBits-1:0]),
      .vlsu_rsp_payload(ResultBits'(1)),
      .rsp_valid(rsp_valid),
      .rsp_ready(rsp_ready_in),
      .rsp_tag(rsp_tag),
      .rsp_metadata(rsp_metadata),
      .rsp_payload(rsp_payload),
      .response_dropped(response_dropped),
      .busy(viq_busy),
      .post_commit_busy(post_commit_busy),
      .viq_count(viq_count)
  );

  // VRF Scoreboard + VRF Arbiter
  wire valu_rd_blocked, valu_wr_blocked, vlsu_rd_blocked, vlsu_wr_blocked;
  wire [31:0] vreg_wr_busy;
  wire sb_valu_active, sb_vlsu_active, sb_vlsu_older;
  wire [3:0] sb_valu_done_row, sb_vlsu_done_row;

  wire [Banks-1:0] valu_rd_ready, valu_rsp_valid, valu_wr_ready;
  wire [Banks-1:0] vlsu_rd_ready, vlsu_rsp_valid, vlsu_wr_ready;
  wire [Banks-1:0][BankBits-1:0] valu_rsp_rdata, vlsu_rsp_rdata;
  wire [Banks-1:0] vrf_rd_valid, vrf_rsp_ready, vrf_wr_valid;
  wire [Banks-1:0][RowBits-1:0] vrf_rd_row, vrf_wr_row;
  wire [Banks-1:0][BankBits-1:0] vrf_wr_wdata;
  wire [Banks-1:0][BankBits/8-1:0] vrf_wr_be;
  wire vlsu_wr_skid_busy;

  // Monotonic row indices for abstract VALU and VLSU engines (4 rows per LMUL=4 op)
  wire [4:0] valu_cur_rd_row = valu_vs2_q + {2'b0, valu_row_rd_q[1:0]};
  wire [4:0] valu_cur_wr_row = valu_vd_q + {2'b0, valu_row_wr_q[1:0]};
  wire [4:0] vlsu_cur_rd_row = vlsu_vd_q + {2'b0, vlsu_row_rd_q[1:0]};
  wire [4:0] vlsu_cur_wr_row = vlsu_vd_q + {2'b0, vlsu_row_wr_q[1:0]};

  wire valu_can_rd = valu_active_q && !valu_rsp_pend_q && (valu_row_rd_q < 3'd4)
      && valu_rd_mask_q[valu_cur_rd_row] && valu_step_rd && !valu_rd_blocked;
  wire valu_can_wr = valu_active_q && !valu_rsp_pend_q && (valu_row_wr_q < 3'd4)
      && (valu_row_wr_q < valu_row_rd_q || !valu_rd_mask_q[valu_cur_rd_row])
      && valu_wr_mask_q[valu_cur_wr_row] && valu_step_wr && !valu_wr_blocked;

  wire vlsu_can_rd = vlsu_active_q && !vlsu_rsp_pend_q && vlsu_is_store_q
      && (vlsu_row_rd_q < 3'd4) && vlsu_rd_mask_q[vlsu_cur_rd_row]
      && vlsu_step_rd && !vlsu_rd_blocked;
  wire vlsu_can_wr = vlsu_active_q && !vlsu_rsp_pend_q && !vlsu_is_store_q
      && (vlsu_row_wr_q < 3'd4) && vlsu_wr_mask_q[vlsu_cur_wr_row]
      && vlsu_step_wr && !vlsu_wr_blocked;

  wire valu_rd_fire_all = valu_can_rd && (&valu_rd_ready);
  wire valu_wr_fire_all = valu_can_wr && (&valu_wr_ready);
  wire vlsu_rd_fire_all = vlsu_can_rd && (&vlsu_rd_ready);
  wire vlsu_wr_fire_all = vlsu_can_wr && (&vlsu_wr_ready);

  assign valu_fast_done = valu_active_q && valu_fast_q && (valu_row_wr_q == 3'd4)
      && valu_finish_req;
  wire valu_done_now = (valu_rsp_pend_q && valu_rsp_ready) || valu_fast_done;
  wire vlsu_done_now = vlsu_rsp_pend_q && vlsu_rsp_ready;

  wire [31:0] vlsu_wr_done_mask = (vlsu_wr_fire_all && vlsu_chain_wr_q)
      ? (32'd1 << vlsu_cur_wr_row) : 32'd0;
  wire [31:0] vlsu_rd_done_mask = (vlsu_rd_fire_all && vlsu_chain_rd_q)
      ? (32'd1 << vlsu_cur_rd_row) : 32'd0;

  rapt_vpu_scoreboard #(
      .Chaining(Chaining)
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
      .valu_speculative(1'b0),
      .valu_launch(valu_launch_fire),
      .valu_launch_chain_wr(issue_chain_wr),
      .valu_launch_vd(issue_insn[11:7]),
      .valu_launch_wr_mask(issue_wr_mask),
      .valu_launch_rd_mask(issue_rd_mask),
      .valu_row_wr_done(valu_wr_fire_all && valu_chain_wr_q),
      .valu_row_wr_reg(valu_cur_wr_row),
      .valu_done(valu_done_now),
      .vlsu_launch(vlsu_launch_fire),
      .vlsu_launch_chain_wr(issue_chain_wr),
      .vlsu_launch_chain_rd(issue_chain_rd),
      .vlsu_launch_vd(issue_insn[11:7]),
      .vlsu_launch_wr_mask(issue_wr_mask),
      .vlsu_launch_rd_mask(issue_rd_mask),
      .vlsu_row_wr_done_mask(vlsu_wr_done_mask),
      .vlsu_row_rd_done_mask(vlsu_rd_done_mask),
      .vlsu_done(vlsu_done_now),
      .valu_rd_reg(valu_cur_rd_row),
      .valu_wr_reg(valu_cur_wr_row),
      .valu_rd_blocked(valu_rd_blocked),
      .valu_wr_blocked(valu_wr_blocked),
      .vlsu_rd_reg(vlsu_cur_rd_row),
      .vlsu_wr_reg(vlsu_cur_wr_row),
      .vlsu_rd_blocked(vlsu_rd_blocked),
      .vlsu_wr_blocked(vlsu_wr_blocked),
      .vreg_wr_busy(vreg_wr_busy),
      .valu_active_o(sb_valu_active),
      .vlsu_active_o(sb_vlsu_active),
      .vlsu_older_o(sb_vlsu_older),
      .valu_done_row_o(sb_valu_done_row),
      .vlsu_done_row_o(sb_vlsu_done_row)
  );

  // Simple 1-cycle synchronous VRF read response stub
  logic [Banks-1:0] vrf_rsp_valid_q;
  always_ff @(posedge clock) begin
    if (reset) begin
      vrf_rsp_valid_q <= '0;
    end else begin
      for (int b = 0; b < Banks; b++) begin
        if (vrf_rd_valid[b]) vrf_rsp_valid_q[b] <= 1'b1;
        else if (vrf_rsp_valid_q[b] && vrf_rsp_ready[b]) vrf_rsp_valid_q[b] <= 1'b0;
      end
    end
  end

  rapt_vpu_vrf_arb #(
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .EnableDualPipe(1'b1)
  ) u_vrf_arb (
      .clock(clock),
      .reset(reset),
      .valu_urgent(valu_urgent_in),
      .valu_rsp_needs_wr(valu_rsp_needs_wr_in && !valu_rsp_needs_rd_in),
      .valu_rsp_needs_rd(valu_rsp_needs_rd_in),
      .valu_rd_valid({Banks{valu_can_rd}}),
      .valu_rd_ready(valu_rd_ready),
      .valu_rd_row({Banks{valu_cur_rd_row}}),
      .valu_rsp_valid(valu_rsp_valid),
      .valu_rsp_ready({Banks{1'b1}}),
      .valu_rsp_rdata(valu_rsp_rdata),
      .valu_wr_valid({Banks{valu_can_wr}}),
      .valu_wr_ready(valu_wr_ready),
      .valu_wr_row({Banks{valu_cur_wr_row}}),
      .valu_wr_wdata({Banks{64'hA5A5_0001}}),
      .valu_wr_be({Banks{8'hFF}}),
      .vlsu_rd_valid({Banks{vlsu_can_rd}}),
      .vlsu_rd_ready(vlsu_rd_ready),
      .vlsu_rd_row({Banks{vlsu_cur_rd_row}}),
      .vlsu_rsp_valid(vlsu_rsp_valid),
      .vlsu_rsp_ready({Banks{1'b1}}),
      .vlsu_rsp_rdata(vlsu_rsp_rdata),
      .vlsu_wr_valid({Banks{vlsu_can_wr}}),
      .vlsu_wr_ready(vlsu_wr_ready),
      .vlsu_wr_row({Banks{vlsu_cur_wr_row}}),
      .vlsu_wr_wdata({Banks{64'h5A5A_0002}}),
      .vlsu_wr_be({Banks{8'hFF}}),
      .vlsu_wr_skid_busy(vlsu_wr_skid_busy),
      .vrf_rd_valid(vrf_rd_valid),
      .vrf_rd_ready({Banks{1'b1}}),
      .vrf_rd_row(vrf_rd_row),
      .vrf_rsp_valid(vrf_rsp_valid_q),
      .vrf_rsp_ready(vrf_rsp_ready),
      .vrf_rsp_rdata({Banks{64'd0}}),
      .vrf_wr_valid(vrf_wr_valid),
      .vrf_wr_ready({Banks{1'b1}}),
      .vrf_wr_row(vrf_wr_row),
      .vrf_wr_wdata(vrf_wr_wdata),
      .vrf_wr_be(vrf_wr_be)
  );

  // Abstract VALU / VLSU engine progression & tag provenance tracking
  always_ff @(posedge clock) begin
    if (reset) begin
      valu_active_q <= 1'b0;
      vlsu_active_q <= 1'b0;
      valu_fast_q <= 1'b0;
      valu_fixed_q <= 1'b0;
      valu_csr_q <= 1'b0;
      vlsu_csr_q <= 1'b0;
      valu_tag_q <= '0;
      vlsu_tag_q <= '0;
      valu_vd_q <= '0;
      valu_vs2_q <= '0;
      vlsu_vd_q <= '0;
      valu_row_rd_q <= '0;
      valu_row_wr_q <= '0;
      vlsu_row_rd_q <= '0;
      vlsu_row_wr_q <= '0;
      vlsu_is_store_q <= 1'b0;
      valu_chain_wr_q <= 1'b0;
      vlsu_chain_wr_q <= 1'b0;
      vlsu_chain_rd_q <= 1'b0;
      valu_wr_mask_q <= '0;
      valu_rd_mask_q <= '0;
      vlsu_wr_mask_q <= '0;
      vlsu_rd_mask_q <= '0;
      valu_rsp_pend_q <= 1'b0;
      vlsu_rsp_pend_q <= 1'b0;
      tag_live_q <= '0;
      tag_auth_q <= '0;
      tag_killed_q <= '0;
    end else begin
      if (cmd_valid && cmd_ready) begin
        if (flush_spec_in || (kill_valid_in && kill_tag_in == cmd_tag_in))
          tag_killed_q[cmd_tag_in] <= 1'b1;
        else tag_live_q[cmd_tag_in] <= 1'b1;
      end
      if (authorize_valid && authorize_ready) begin
        tag_auth_q[authorize_tag] <= 1'b1;
      end
      if (kill_valid_in && tag_live_q[kill_tag_in] && !tag_auth_q[kill_tag_in]) begin
        tag_killed_q[kill_tag_in] <= 1'b1;
      end
      if (flush_spec_in) begin
        tag_killed_q <= tag_killed_q | (tag_live_q & ~tag_auth_q);
      end

      if (valu_launch_fire) begin
        valu_active_q <= 1'b1;
        valu_fast_q <= issue_fast_committed;
        valu_fixed_q <= issue_insn[31:26] == 6'h20 && issue_insn[6:0] == 7'h57;
        valu_csr_q <= issue_changes_csr;
        valu_tag_q <= issue_tag;
        valu_vd_q <= issue_insn[11:7];
        valu_vs2_q <= issue_insn[24:20];
        valu_row_rd_q <= '0;
        valu_row_wr_q <= '0;
        valu_chain_wr_q <= issue_chain_wr;
        valu_wr_mask_q <= issue_wr_mask;
        valu_rd_mask_q <= issue_rd_mask;
        valu_rsp_pend_q <= 1'b0;
      end else if (valu_done_now) begin
        valu_active_q <= 1'b0;
        valu_rsp_pend_q <= 1'b0;
      end else if (valu_active_q) begin
        if (valu_rd_fire_all) valu_row_rd_q <= valu_row_rd_q + 3'd1;
        if (valu_wr_fire_all) valu_row_wr_q <= valu_row_wr_q + 3'd1;
        if (!valu_fast_q && (valu_row_wr_q == 3'd4 || valu_wr_mask_q == 32'd0)
            && valu_finish_req) begin
          valu_rsp_pend_q <= 1'b1;
        end
      end

      if (vlsu_launch_fire) begin
        vlsu_active_q <= 1'b1;
        vlsu_csr_q <= issue_changes_csr;
        vlsu_tag_q <= issue_tag;
        vlsu_vd_q <= issue_insn[11:7];
        vlsu_row_rd_q <= '0;
        vlsu_row_wr_q <= '0;
        vlsu_is_store_q <= (issue_insn[6:0] == 7'h27);
        vlsu_chain_wr_q <= issue_chain_wr;
        vlsu_chain_rd_q <= issue_chain_rd;
        vlsu_wr_mask_q <= issue_wr_mask;
        vlsu_rd_mask_q <= issue_rd_mask;
        vlsu_rsp_pend_q <= 1'b0;
      end else if (vlsu_done_now) begin
        vlsu_active_q <= 1'b0;
        vlsu_rsp_pend_q <= 1'b0;
      end else if (vlsu_active_q) begin
        if (vlsu_rd_fire_all) vlsu_row_rd_q <= vlsu_row_rd_q + 3'd1;
        if (vlsu_wr_fire_all) vlsu_row_wr_q <= vlsu_row_wr_q + 3'd1;
        if (((vlsu_is_store_q && vlsu_row_rd_q == 3'd4)
             || (!vlsu_is_store_q && vlsu_row_wr_q == 3'd4 && !vlsu_wr_skid_busy))
            && vlsu_finish_req) begin
          vlsu_rsp_pend_q <= 1'b1;
        end
      end
    end
  end

  // Formal reset assumption & end-to-end safety + liveness + cover assertions
  logic started_q = 1'b0;
  logic [Banks-1:0] prev_skid_drain_idle_q;
  logic [Banks-1:0] prev_vlsu_push_q;
  logic [Banks-1:0][RowBits-1:0] prev_vlsu_row_q;

  always_ff @(posedge clock) begin
    if (!started_q) assume (reset);
    started_q <= 1'b1;
    for (int b = 0; b < Banks; b++) begin
      prev_skid_drain_idle_q[b] <= !reset && u_vrf_arb.g_dual_pipe.skid_aged_q[b]
          && !valu_urgent_in && !vlsu_can_wr;
      prev_vlsu_push_q[b] <= !reset && vlsu_can_wr && vlsu_wr_ready[b];
      prev_vlsu_row_q[b] <= vlsu_cur_wr_row;
    end

    if (!reset) begin
      if (valu_active_q && valu_fast_q && valu_fixed_q) assert (fixed_pending);
      if (valu_launch_fire && issue_insn[14:12] == 3'b111) assert (!fixed_pending);

      // 1. Speculative isolation: only authorized (never killed) tags launch
      if (valu_launch_fire || vlsu_launch_fire) begin
        assert (tag_auth_q[issue_tag] || (authorize_valid && authorize_ready
                                          && authorize_tag == issue_tag));
        assert (!tag_killed_q[issue_tag]);
      end

      // 2. Architectural VRF writes occur only while an authorized writer owns the VRF
      for (int b = 0; b < Banks; b++) begin
        if (vrf_wr_valid[b]) begin
          assert (valu_active_q || vlsu_active_q || vlsu_wr_skid_busy);
        end
        // 3. Zero same-address RW collision on every VRF bank
        assert (!(vrf_rd_valid[b] && vrf_wr_valid[b] && vrf_rd_row[b] == vrf_wr_row[b]));
      end

      // 4. Strict RAW / WAW / WAR enforcement between concurrent pipes
      if (valu_active_q && vlsu_active_q) begin
        if (sb_vlsu_older) begin
          // VLSU is older: younger VALU must respect VLSU remaining writes/reads
          if (valu_rd_fire_all) assert (!u_scoreboard.vlsu_wr_rem_q[valu_cur_rd_row]);
          if (valu_wr_fire_all) begin
            assert (!u_scoreboard.vlsu_wr_rem_q[valu_cur_wr_row]);
            assert (!u_scoreboard.vlsu_rd_rem_q[valu_cur_wr_row]);
          end
          // Older VLSU is NEVER blocked by younger VALU (deadlock freedom)
          assert (!vlsu_rd_blocked && !vlsu_wr_blocked);
        end else begin
          // VALU is older: younger VLSU must respect VALU remaining writes/reads
          if (vlsu_rd_fire_all) assert (!u_scoreboard.valu_wr_rem_q[vlsu_cur_rd_row]);
          if (vlsu_wr_fire_all) begin
            assert (!u_scoreboard.valu_wr_rem_q[vlsu_cur_wr_row]);
            assert (!u_scoreboard.valu_rd_rem_q[vlsu_cur_wr_row]);
          end
          // Older VALU is NEVER blocked by younger VLSU (deadlock freedom)
          assert (!valu_rd_blocked && !valu_wr_blocked);
        end

        // Under Chaining=0, concurrent pipes must be completely register-disjoint
        if (!Chaining) begin
          assert ((valu_wr_mask_q & vlsu_wr_mask_q) == 32'd0);
          assert ((valu_rd_mask_q & vlsu_wr_mask_q) == 32'd0);
          assert ((valu_wr_mask_q & vlsu_rd_mask_q) == 32'd0);
        end
      end

      // 5. v0 mask hazard: masked candidate never launches while older writes v0
      if (valu_launch_fire && cand_uses_v0) assert (!u_scoreboard.vlsu_wr_rem_q[0]);
      if (vlsu_launch_fire && cand_uses_v0) assert (!u_scoreboard.valu_wr_rem_q[0]);

      // 6. Lossless write-buffer & bounded 2-cycle drain
      for (int b = 0; b < Banks; b++) begin
        if (u_vrf_arb.g_dual_pipe.skid_aged_q[b] && !valu_urgent_in) begin
          assert (u_vrf_arb.g_dual_pipe.drain_skid[b]);
        end
        if (prev_skid_drain_idle_q[b]) assert (!u_vrf_arb.g_dual_pipe.skid_valid_q[b]);
        if (prev_vlsu_push_q[b]) begin
          assert (u_vrf_arb.g_dual_pipe.skid_valid_q[b]);
        end
      end

      // 6b. VRF arbiter never drops a VALU read response on write or read stall
      //     (including masked-off data_be == 0 beats where valu_wr_valid == 0),
      //     and a stalled VALU response never blocks VLSU from reading u_vrf.
      if ((|valu_rsp_valid) && valu_rsp_needs_wr_in && !valu_rsp_needs_rd_in
          && !(&valu_wr_ready)) begin
        assert (!(|u_vrf_arb.g_dual_pipe.valu_rsp_consume));
      end
      if ((|valu_rsp_valid) && valu_rsp_needs_rd_in && valu_can_rd && !(&valu_rd_ready)) begin
        assert (!(|u_vrf_arb.g_dual_pipe.valu_rsp_consume));
      end
      for (int b = 0; b < Banks; b++) begin
        if (vrf_rsp_valid_q[b] && !u_vrf_arb.g_dual_pipe.rd_owner_q[b]) begin
          assert (vrf_rsp_ready[b]);
        end
        // Never let VALU bypass an uncommitted VLSU skid write to the same row.
        assert (!(u_vrf_arb.g_dual_pipe.valu_wr_sel[b]
                  && u_vrf_arb.g_dual_pipe.skid_valid_q[b]
                  && u_vrf_arb.g_dual_pipe.skid_row_q[b] == valu_cur_wr_row));
      end

      // 7. Non-vacuous covers proving real W5-1 + W5-2 concurrency & chaining
      cover_viq_full : cover (viq_count == 3'(Entries));
      cover_spec_kill : cover (cancelled && authorized);
      cover_dual_pipe : cover (valu_active_q && vlsu_active_q);
      cover_vrf_skid : cover (valu_wr_fire_all && vlsu_wr_fire_all);
      if (Chaining) begin
        cover_chain_vle_to_valu :
        cover (
            valu_active_q && vlsu_active_q && sb_vlsu_older
            && (sb_vlsu_done_row > 4'd0) && (u_scoreboard.vlsu_wr_rem_q != 32'd0)
            && valu_rd_fire_all && vlsu_wr_mask_q[valu_cur_rd_row]
        );
        cover_chain_valu_to_vse :
        cover (
            valu_active_q && vlsu_active_q && !sb_vlsu_older
            && (sb_valu_done_row > 4'd0) && (u_scoreboard.valu_wr_rem_q != 32'd0)
            && vlsu_rd_fire_all && valu_wr_mask_q[vlsu_cur_rd_row]
        );
      end
    end
  end
endmodule
