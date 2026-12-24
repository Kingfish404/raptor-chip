`include "rapt_sva.svh"

// VPU register scoreboard with 32-bit write-busy tracking, per-register
// row-level chaining granularity (LMUL=1/2/4/8), v0 mask hazard protection,
// and strict age-asymmetric RAW/WAW/WAR enforcement between VALU and VLSU.
//
// Age invariant (deadlock freedom):
//   At most 1 VALU and 1 VLSU instruction execute concurrently. The older pipe
//   is NEVER blocked by the younger pipe, guaranteeing bounded completion and
//   deadlock freedom under both Chaining=0 and Chaining=1.
module rapt_vpu_scoreboard #(
    parameter bit Enable = 1'b1,
    parameter bit Chaining = 1'b1
) (
    input  logic        clock,
    input  logic        reset,
    // Authorized-but-unlaunched VIQ write masks (for architectural busy visibility)
    input  logic [31:0] viq_auth_wr_mask,
    // Candidate head VIQ entry launch query
    input  logic        cand_valid,
    input  logic        cand_is_mem,
    input  logic        cand_serial,
    input  logic        cand_chain_ok,
    input  logic        cand_uses_v0,
    input  logic [31:0] cand_wr_mask,
    input  logic [31:0] cand_rd_mask,
    output logic        cand_can_launch,
    // VALU lifecycle & row progress
    input  logic        valu_launch,
    input  logic        valu_speculative,
    input  logic        valu_launch_chain_wr,
    input  logic [4:0]  valu_launch_vd,
    input  logic [31:0] valu_launch_wr_mask,
    input  logic [31:0] valu_launch_rd_mask,
    input  logic        valu_row_wr_done,
    input  logic [4:0]  valu_row_wr_reg,
    input  logic        valu_done,
    // VLSU lifecycle & row progress
    input  logic        vlsu_launch,
    input  logic        vlsu_launch_chain_wr,
    input  logic        vlsu_launch_chain_rd,
    input  logic [4:0]  vlsu_launch_vd,
    input  logic [31:0] vlsu_launch_wr_mask,
    input  logic [31:0] vlsu_launch_rd_mask,
    input  logic [31:0] vlsu_row_wr_done_mask,
    input  logic [31:0] vlsu_row_rd_done_mask,
    input  logic        vlsu_done,
    // Per-row VRF access hazard queries (checked before every VRF read/write)
    input  logic [4:0]  valu_rd_reg,
    input  logic [4:0]  valu_wr_reg,
    output logic        valu_rd_blocked,
    output logic        valu_wr_blocked,
    input  logic [4:0]  vlsu_rd_reg,
    input  logic [4:0]  vlsu_wr_reg,
    output logic        vlsu_rd_blocked,
    output logic        vlsu_wr_blocked,
    // Observability / status
    output logic [31:0] vreg_wr_busy,
    output logic        valu_active_o,
    output logic        vlsu_active_o,
    output logic        vlsu_older_o,
    output logic [3:0]  valu_done_row_o,
    output logic [3:0]  vlsu_done_row_o
);
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] valu_wr_rem_q, valu_rd_rem_q;
  logic [31:0] vlsu_wr_rem_q, vlsu_rd_rem_q;
  /* verilator lint_on UNUSEDSIGNAL */

  if (!Enable) begin : g_bypass
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_sb = valu_speculative || (|viq_auth_wr_mask) || cand_is_mem
        || cand_serial || cand_chain_ok
        || cand_uses_v0 || (|cand_wr_mask) || (|cand_rd_mask) || valu_launch_chain_wr
        || (|valu_launch_vd) || (|valu_launch_wr_mask) || (|valu_launch_rd_mask)
        || valu_row_wr_done || (|valu_row_wr_reg) || vlsu_launch_chain_wr
        || vlsu_launch_chain_rd || (|vlsu_launch_vd) || (|vlsu_launch_wr_mask)
        || (|vlsu_launch_rd_mask) || (|vlsu_row_wr_done_mask) || (|vlsu_row_rd_done_mask)
        || (|valu_rd_reg) || (|valu_wr_reg) || (|vlsu_rd_reg) || (|vlsu_wr_reg);
    /* verilator lint_on UNUSEDSIGNAL */
    logic valu_active_q, vlsu_active_q;
    always_ff @(posedge clock) begin
      if (reset) begin
        valu_active_q <= 1'b0;
        vlsu_active_q <= 1'b0;
      end else begin
        if (valu_launch) valu_active_q <= 1'b1;
        else if (valu_done) valu_active_q <= 1'b0;
        if (vlsu_launch) vlsu_active_q <= 1'b1;
        else if (vlsu_done) vlsu_active_q <= 1'b0;
      end
    end
    assign valu_wr_rem_q   = 32'd0;
    assign valu_rd_rem_q   = 32'd0;
    assign vlsu_wr_rem_q   = 32'd0;
    assign vlsu_rd_rem_q   = 32'd0;
    assign cand_can_launch = cand_valid && !valu_active_q && !vlsu_active_q;
    assign valu_rd_blocked = 1'b0;
    assign valu_wr_blocked = 1'b0;
    assign vlsu_rd_blocked = 1'b0;
    assign vlsu_wr_blocked = 1'b0;
    assign vreg_wr_busy    = 32'd0;
    assign valu_active_o   = valu_active_q;
    assign vlsu_active_o   = vlsu_active_q;
    assign vlsu_older_o    = 1'b0;
    assign valu_done_row_o = 4'd0;
    assign vlsu_done_row_o = 4'd0;
  end else begin : g_sb
    logic valu_active_q, vlsu_active_q, vlsu_older_q;
    logic valu_chain_wr_q, vlsu_chain_wr_q, vlsu_chain_rd_q;
    logic [3:0] valu_done_row_q, vlsu_done_row_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [4:0] valu_vd_q, vlsu_vd_q;
    /* verilator lint_on UNUSEDSIGNAL */

    assign valu_active_o   = valu_active_q;
    assign vlsu_active_o   = vlsu_active_q;
    assign vlsu_older_o    = vlsu_older_q;
    assign valu_done_row_o = valu_done_row_q;
    assign vlsu_done_row_o = vlsu_done_row_q;
    // The external busy view describes authorized writes only. An FP
    // preview still participates in all internal hazard checks below.
    assign vreg_wr_busy = (valu_speculative ? 32'd0 : valu_wr_rem_q)
        | vlsu_wr_rem_q | viq_auth_wr_mask;

    // Next-cycle remaining masks of active pipes (used for back-to-back launch checks
    // when the target pipe is completing on this edge while the other pipe stays active).
    wire [31:0] valu_wr_after_row = (Chaining && valu_chain_wr_q && valu_row_wr_done)
      ? (valu_wr_rem_q & ~(32'd1 << valu_row_wr_reg)) : valu_wr_rem_q;
    wire [31:0] vlsu_wr_after_row = (Chaining && vlsu_chain_wr_q)
      ? (vlsu_wr_rem_q & ~vlsu_row_wr_done_mask) : vlsu_wr_rem_q;
    wire [31:0] vlsu_rd_after_row = (Chaining && vlsu_chain_rd_q)
      ? (vlsu_rd_rem_q & ~vlsu_row_rd_done_mask) : vlsu_rd_rem_q;

    // Candidate launch gating against the OTHER active pipe (purely registered
    // active flags break any combinational path from rsp_ready back into launch).
    wire other_active   = cand_is_mem ? valu_active_q : vlsu_active_q;
    wire [31:0] other_wr_rem = cand_is_mem ? valu_wr_rem_q : vlsu_wr_rem_q;
    wire [31:0] other_rd_rem = cand_is_mem ? valu_rd_rem_q : vlsu_rd_rem_q;
    wire other_chain_wr = cand_is_mem ? valu_chain_wr_q : vlsu_chain_wr_q;
    wire other_chain_rd = cand_is_mem ? 1'b0 : vlsu_chain_rd_q;

    wire raw_hazard = |(cand_rd_mask & other_wr_rem);
    wire waw_hazard = |(cand_wr_mask & other_wr_rem);
    wire war_hazard = |(cand_wr_mask & other_rd_rem);
    // Keep v0 mask writes settled before a masked consumer launches so predicate
    // caching and v0 mask reads observe the complete 128-bit predicate register.
    wire v0_mask_hazard = cand_uses_v0 && other_wr_rem[0];
    wire both_idle = !valu_active_q && !vlsu_active_q;

    always_comb begin
      if (!cand_valid) begin
        cand_can_launch = 1'b0;
      end else if (cand_serial) begin
        cand_can_launch = both_idle;
      end else if (!other_active) begin
        cand_can_launch = 1'b1;
      end else if (Chaining) begin
        // With row-level chaining enabled:
        // - RAW/WAW can overlap when both pipes operate in monotonic row order
        //   (per-row VRF gating stalls individual row accesses until released).
        // - WAR against an older monotonic VLSU store can also overlap safely;
        //   WAR against an older VALU waits for VALU completion.
        cand_can_launch = !v0_mask_hazard
          && (!(raw_hazard || waw_hazard) || (cand_chain_ok && other_chain_wr))
          && (!war_hazard || (cand_chain_ok && other_chain_rd));
      end else begin
        // Chaining=0: concurrent execution allowed only for register-disjoint ops.
        cand_can_launch = !(raw_hazard || waw_hazard || war_hazard || v0_mask_hazard);
      end
    end

    // Strict age-asymmetric per-row VRF gating:
    // ONLY the younger pipe (including a same-cycle fast-launch while the other
    // pipe is already active) checks the older pipe's remaining masks.
    wire valu_is_younger = vlsu_active_q && (!valu_active_q || vlsu_older_q);
    wire vlsu_is_younger = valu_active_q && (!vlsu_active_q || !vlsu_older_q);

    assign valu_rd_blocked = valu_is_younger && vlsu_wr_rem_q[valu_rd_reg];
    assign valu_wr_blocked = valu_is_younger
      && (vlsu_wr_rem_q[valu_wr_reg] || vlsu_rd_rem_q[valu_wr_reg]);
    assign vlsu_rd_blocked = vlsu_is_younger && valu_wr_rem_q[vlsu_rd_reg];
    assign vlsu_wr_blocked = vlsu_is_younger
      && (valu_wr_rem_q[vlsu_wr_reg] || valu_rd_rem_q[vlsu_wr_reg]);

    // Count how many new VLSU rows cleared this cycle for done_row telemetry.
    wire [31:0] vlsu_newly_cleared = (Chaining && vlsu_chain_wr_q)
      ? (vlsu_wr_rem_q & vlsu_row_wr_done_mask) : 32'd0;
    wire [3:0] vlsu_clear_cnt = 4'($countones(vlsu_newly_cleared));

    wire valu_stays = valu_active_q && !valu_done;
    wire vlsu_stays = vlsu_active_q && !vlsu_done;

    always_ff @(posedge clock) begin
      if (reset) begin
        valu_active_q   <= 1'b0;
        vlsu_active_q   <= 1'b0;
        vlsu_older_q    <= 1'b0;
        valu_chain_wr_q <= 1'b0;
        vlsu_chain_wr_q <= 1'b0;
        vlsu_chain_rd_q <= 1'b0;
        valu_wr_rem_q   <= '0;
        valu_rd_rem_q   <= '0;
        vlsu_wr_rem_q   <= '0;
        vlsu_rd_rem_q   <= '0;
        valu_done_row_q <= '0;
        vlsu_done_row_q <= '0;
        valu_vd_q       <= '0;
        vlsu_vd_q       <= '0;
      end else begin
        // VALU state update
        if (valu_launch) begin
          valu_active_q   <= 1'b1;
          valu_chain_wr_q <= valu_launch_chain_wr;
          valu_vd_q       <= valu_launch_vd;
          valu_wr_rem_q   <= valu_launch_wr_mask;
          valu_rd_rem_q   <= valu_launch_rd_mask;
          valu_done_row_q <= 4'd0;
        end else if (valu_done) begin
          valu_active_q   <= 1'b0;
          valu_chain_wr_q <= 1'b0;
          valu_wr_rem_q   <= '0;
          valu_rd_rem_q   <= '0;
          valu_done_row_q <= 4'd0;
        end else if (valu_active_q) begin
          valu_wr_rem_q <= valu_wr_after_row;
          if (Chaining && valu_chain_wr_q && valu_row_wr_done
              && valu_wr_rem_q[valu_row_wr_reg]) begin
            valu_done_row_q <= valu_done_row_q + 4'd1;
          end
        end

        // VLSU state update
        if (vlsu_launch) begin
          vlsu_active_q   <= 1'b1;
          vlsu_chain_wr_q <= vlsu_launch_chain_wr;
          vlsu_chain_rd_q <= vlsu_launch_chain_rd;
          vlsu_vd_q       <= vlsu_launch_vd;
          vlsu_wr_rem_q   <= vlsu_launch_wr_mask;
          vlsu_rd_rem_q   <= vlsu_launch_rd_mask;
          vlsu_done_row_q <= 4'd0;
        end else if (vlsu_done) begin
          vlsu_active_q   <= 1'b0;
          vlsu_chain_wr_q <= 1'b0;
          vlsu_chain_rd_q <= 1'b0;
          vlsu_wr_rem_q   <= '0;
          vlsu_rd_rem_q   <= '0;
          vlsu_done_row_q <= 4'd0;
        end else if (vlsu_active_q) begin
          vlsu_wr_rem_q <= vlsu_wr_after_row;
          vlsu_rd_rem_q <= vlsu_rd_after_row;
          if (vlsu_clear_cnt != 4'd0) begin
            vlsu_done_row_q <= vlsu_done_row_q + vlsu_clear_cnt;
          end
        end

        // Age bit update: an already-active pipe is always older than a newly
        // launching pipe.
        if (valu_launch && !vlsu_launch) begin
          vlsu_older_q <= vlsu_stays;
        end else if (vlsu_launch && !valu_launch) begin
          vlsu_older_q <= !valu_stays;
        end else if (valu_done && !valu_launch) begin
          vlsu_older_q <= vlsu_stays;
        end else if (vlsu_done && !vlsu_launch) begin
          vlsu_older_q <= 1'b0;
        end
      end
    end

    // Safety invariants
    `RAPT_SVA_IMPLY(clock, reset, VPU_SB_OLDER_NEVER_BLOCKED_VALU,
                    valu_active_q && (!vlsu_active_q || !vlsu_older_q),
                    !valu_rd_blocked && !valu_wr_blocked)
    `RAPT_SVA_IMPLY(clock, reset, VPU_SB_OLDER_NEVER_BLOCKED_VLSU,
                    vlsu_active_q && (!valu_active_q || vlsu_older_q),
                    !vlsu_rd_blocked && !vlsu_wr_blocked)
    `RAPT_SVA_IMPLY(clock, reset, VPU_SB_IDLE_ZERO_MASKS, !valu_active_q,
                    valu_wr_rem_q == '0 && valu_rd_rem_q == '0)
    `RAPT_SVA_IMPLY(clock, reset, VPU_SB_VLSU_IDLE_ZERO_MASKS, !vlsu_active_q,
                    vlsu_wr_rem_q == '0 && vlsu_rd_rem_q == '0)
  end
endmodule
