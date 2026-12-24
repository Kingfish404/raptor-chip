`include "rapt_sva.svh"

// Dual-pipeline (VALU + VLSU) 1R1W VRF bank arbiter.
// Mediates simultaneous 128-bit VALU and variable-width VLSU access onto rapt_vpu_vrf's
// independent 1R1W banks:
// - Independent read and write ports allow simultaneous read + write on
//   different rows (e.g., VLSU load writing row k while VALU reads row k-1).
// - A 1-entry per-bank write skid absorbs simultaneous VALU+VLSU write
//   conflicts without stalling lockstep VALU pipelines, and protects against
//   reading an uncommitted skid row.
// - Atomic row reads and VLSU row writes fire both banks together or neither.
// - Never issues a same-bank same-row read+write collision.
module rapt_vpu_vrf_arb #(
    parameter int VLEN = 128,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks),
    parameter bit EnableDualPipe = 1'b1
) (
    input  logic                              clock,
    input  logic                              reset,
    input  logic                              valu_urgent,
    input  logic                              valu_rsp_needs_wr,
    input  logic                              valu_rsp_needs_rd,
    // VALU / general engine VRF port
    input  logic [Banks-1:0]                  valu_rd_valid,
    output logic [Banks-1:0]                  valu_rd_ready,
    input  logic [Banks-1:0][RowBits-1:0]     valu_rd_row,
    output logic [Banks-1:0]                  valu_rsp_valid,
    input  logic [Banks-1:0]                  valu_rsp_ready,
    output logic [Banks-1:0][BankBits-1:0]    valu_rsp_rdata,
    input  logic [Banks-1:0]                  valu_wr_valid,
    output logic [Banks-1:0]                  valu_wr_ready,
    input  logic [Banks-1:0][RowBits-1:0]     valu_wr_row,
    input  logic [Banks-1:0][BankBits-1:0]    valu_wr_wdata,
    input  logic [Banks-1:0][BankBits/8-1:0]  valu_wr_be,
    // VLSU (independent memory engine) VRF port
    input  logic [Banks-1:0]                  vlsu_rd_valid,
    output logic [Banks-1:0]                  vlsu_rd_ready,
    input  logic [Banks-1:0][RowBits-1:0]     vlsu_rd_row,
    output logic [Banks-1:0]                  vlsu_rsp_valid,
    input  logic [Banks-1:0]                  vlsu_rsp_ready,
    output logic [Banks-1:0][BankBits-1:0]    vlsu_rsp_rdata,
    input  logic [Banks-1:0]                  vlsu_wr_valid,
    output logic [Banks-1:0]                  vlsu_wr_ready,
    input  logic [Banks-1:0][RowBits-1:0]     vlsu_wr_row,
    input  logic [Banks-1:0][BankBits-1:0]    vlsu_wr_wdata,
    input  logic [Banks-1:0][BankBits/8-1:0]  vlsu_wr_be,
    output logic                              vlsu_wr_skid_busy,
    // Downstream rapt_vpu_vrf port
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
    output logic [Banks-1:0][BankBits/8-1:0]  vrf_wr_be
);
  if (!EnableDualPipe) begin : g_single_pipe
    // Mutually-exclusive pass-through (zero skid buffer) when dual-pipe is disabled.
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_arb = valu_urgent ^ valu_rsp_needs_wr ^ valu_rsp_needs_rd;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [Banks-1:0] rd_owner_q;
    for (genvar b = 0; b < Banks; b++) begin : g_sp_bank
      assign vrf_rd_valid[b] = valu_rd_valid[b] || vlsu_rd_valid[b];
      assign valu_rd_ready[b] = vrf_rd_ready[b];
      assign vlsu_rd_ready[b] = vrf_rd_ready[b];
      assign vrf_rd_row[b] = vlsu_rd_valid[b] ? vlsu_rd_row[b] : valu_rd_row[b];
      assign valu_rsp_valid[b] = vrf_rsp_valid[b] && !rd_owner_q[b];
      assign vlsu_rsp_valid[b] = vrf_rsp_valid[b] && rd_owner_q[b];
      assign vrf_rsp_ready[b] = rd_owner_q[b] ? vlsu_rsp_ready[b] : valu_rsp_ready[b];
      assign valu_rsp_rdata[b] = vrf_rsp_rdata[b];
      assign vlsu_rsp_rdata[b] = vrf_rsp_rdata[b];
      assign vrf_wr_valid[b] = valu_wr_valid[b] || vlsu_wr_valid[b];
      assign valu_wr_ready[b] = vrf_wr_ready[b];
      assign vlsu_wr_ready[b] = vrf_wr_ready[b];
      assign vrf_wr_row[b] = vlsu_wr_valid[b] ? vlsu_wr_row[b] : valu_wr_row[b];
      assign vrf_wr_wdata[b] = vlsu_wr_valid[b] ? vlsu_wr_wdata[b] : valu_wr_wdata[b];
      assign vrf_wr_be[b] = vlsu_wr_valid[b] ? vlsu_wr_be[b] : valu_wr_be[b];
      always_ff @(posedge clock) begin
        if (reset) rd_owner_q[b] <= 1'b0;
        else if (valu_rd_valid[b] && vrf_rd_ready[b]) rd_owner_q[b] <= 1'b0;
        else if (vlsu_rd_valid[b] && vrf_rd_ready[b]) rd_owner_q[b] <= 1'b1;
      end
    end
    assign vlsu_wr_skid_busy = 1'b0;
  end else begin : g_dual_pipe
    // 1-entry per-bank registered write buffer for VLSU writes.
    // Registering VLSU writes breaks the combinational path from L1D/VM-bridge
    // load responses through scoreboard/arbiter into VRF SRAM setup and VALU
    // read-after-write hazard checks, while sustaining 1 beat/cycle streaming.
    logic [Banks-1:0] skid_valid_q;
    logic [Banks-1:0] skid_aged_q;
    logic [Banks-1:0][RowBits-1:0] skid_row_q;
    logic [Banks-1:0][BankBits-1:0] skid_wdata_q;
    logic [Banks-1:0][BankBits/8-1:0] skid_be_q;
    logic [Banks-1:0] drain_skid;
    logic [Banks-1:0] valu_wr_sel;
    logic [Banks-1:0] vlsu_wr_fire, skid_ready;
    wire vlsu_wr_atomic = (Banks > 1) && (&vlsu_wr_valid);

    // A full row reserves both skid slots on the same edge.
    // Give VALU first shot when a fresh VLSU beat arrives; if that blocks a
    // buffered VLSU beat, skid_aged_q guarantees the buffered beat drains next.
    // Never let VALU bypass a buffered older VLSU write to the same row (WAW).
    logic [Banks-1:0] skid_waw_hazard;
    for (genvar b = 0; b < Banks; b++) begin : g_skid_waw
      assign skid_waw_hazard[b] = skid_valid_q[b] && (skid_row_q[b] == valu_wr_row[b]);
    end
    wire skid_blocks_valu = (!valu_urgent && (|skid_aged_q)) || (|skid_waw_hazard);
    assign vlsu_wr_skid_busy = |skid_valid_q;

    for (genvar b = 0; b < Banks; b++) begin : g_write_bank
      assign valu_wr_ready[b] = vrf_wr_ready[b] && !skid_blocks_valu;
      assign valu_wr_sel[b] = valu_wr_valid[b] && valu_wr_ready[b];
      assign drain_skid[b] = skid_valid_q[b] && !valu_wr_sel[b];
      assign skid_ready[b] = !skid_valid_q[b] || (drain_skid[b] && vrf_wr_ready[b]);
      assign vlsu_wr_ready[b] = vlsu_wr_atomic ? &skid_ready : skid_ready[b];
      assign vlsu_wr_fire[b] = vlsu_wr_valid[b] && vlsu_wr_ready[b];

      // 2:1 write mux (VALU vs registered VLSU skid): preserves VRF SRAM setup.
      assign vrf_wr_valid[b] = valu_wr_sel[b] || skid_valid_q[b];
      assign vrf_wr_row[b] = valu_wr_sel[b] ? valu_wr_row[b] : skid_row_q[b];
      assign vrf_wr_wdata[b] = valu_wr_sel[b] ? valu_wr_wdata[b] : skid_wdata_q[b];
      assign vrf_wr_be[b] = valu_wr_sel[b] ? valu_wr_be[b] : skid_be_q[b];

      always_ff @(posedge clock) begin
        if (reset) begin
          skid_valid_q[b] <= 1'b0;
          skid_aged_q[b] <= 1'b0;
        end else begin
          if (vlsu_wr_fire[b]) begin
            skid_valid_q[b] <= 1'b1;
            skid_aged_q[b] <= 1'b0;
          end else if (drain_skid[b] && vrf_wr_ready[b]) begin
            skid_valid_q[b] <= 1'b0;
            skid_aged_q[b] <= 1'b0;
          end else if (skid_valid_q[b] && !drain_skid[b]) begin
            skid_aged_q[b] <= 1'b1;
          end
        end
        // Only valid slots own data. No reset or clear mux on the payload.
        if (vlsu_wr_fire[b]) begin
          skid_row_q[b] <= vlsu_wr_row[b];
          skid_wdata_q[b] <= vlsu_wr_wdata[b];
          skid_be_q[b] <= vlsu_wr_be[b];
        end
      end
    end

    // Read response ownership (0 = VALU, 1 = VLSU), 1-entry per-bank VALU
    // response skid buffer (frees u_vrf's single response slot immediately so a
    // stalled younger VALU can never block an older VLSU read), and fair
    // tie-breaker.
    logic [Banks-1:0] rd_owner_q;
    logic [Banks-1:0] valu_buf_valid_q;
    logic [Banks-1:0][BankBits-1:0] valu_buf_rdata_q;
    logic last_rd_vlsu_q;
    logic [Banks-1:0] valu_sram_rsp, vlsu_sram_rsp_stall, sram_rsp_free;
    logic [Banks-1:0] valu_rsp_consume, valu_rsp_free;
    logic [Banks-1:0] valu_rw_hazard, vlsu_rw_hazard;
    logic [Banks-1:0] valu_bank_ok, vlsu_bank_ok;
    logic [Banks-1:0] valu_rd_grant, vlsu_rd_grant;
    logic [Banks-1:0] valu_rd_fire, vlsu_rd_fire;

    for (genvar b = 0; b < Banks; b++) begin : g_rsp_out
      assign valu_sram_rsp[b] = vrf_rsp_valid[b] && !rd_owner_q[b];
      assign valu_rsp_valid[b] = valu_buf_valid_q[b] || valu_sram_rsp[b];
      assign vlsu_rsp_valid[b] = vrf_rsp_valid[b] && rd_owner_q[b];
      assign valu_rsp_rdata[b] = valu_buf_valid_q[b] ? valu_buf_rdata_q[b] : vrf_rsp_rdata[b];
      assign vlsu_rsp_rdata[b] = vrf_rsp_rdata[b];
      assign vlsu_sram_rsp_stall[b] = vlsu_rsp_valid[b] && !vlsu_rsp_ready[b];
      // Drain VALU SRAM responses immediately into valu_buf_rdata_q on stall.
      assign vrf_rsp_ready[b] = rd_owner_q[b] ? vlsu_rsp_ready[b] : !valu_buf_valid_q[b];
      assign sram_rsp_free[b] = !vrf_rsp_valid[b] || vrf_rsp_ready[b];
      // Compare both writers in parallel, before selecting the SRAM payload.
      assign valu_rw_hazard[b] = (valu_wr_sel[b] && valu_wr_row[b] == valu_rd_row[b])
          || (skid_valid_q[b] && skid_row_q[b] == valu_rd_row[b]);
      assign vlsu_rw_hazard[b] = (valu_wr_sel[b] && valu_wr_row[b] == vlsu_rd_row[b])
          || (skid_valid_q[b] && skid_row_q[b] == vlsu_rd_row[b]);
    end

    wire valu_rd_atomic = (Banks > 1) && (&valu_rd_valid);
    wire valu_want_rd = |valu_rd_valid;
    wire vlsu_want_rd = |vlsu_rd_valid;
    wire valu_holds_rd_rsp = (|valu_rsp_valid) && valu_rsp_needs_rd;
    wire vlsu_wins_conflict = vlsu_want_rd && valu_want_rd && !valu_urgent
        && !valu_holds_rd_rsp && !last_rd_vlsu_q;
    wire valu_wr_stalled = valu_rsp_needs_wr && !(&valu_wr_ready);
    wire valu_rd_stalled = valu_holds_rd_rsp && valu_want_rd
        && ((|valu_rw_hazard) || vlsu_wins_conflict || (|vlsu_sram_rsp_stall));
    wire valu_rsp_hold = (|valu_rsp_valid) && (valu_wr_stalled || valu_rd_stalled);

    for (genvar b = 0; b < Banks; b++) begin : g_read_prep
      assign valu_rsp_consume[b] = valu_rsp_valid[b] && valu_rsp_ready[b] && !valu_rsp_hold;
      assign valu_rsp_free[b] = !valu_rsp_valid[b] || valu_rsp_consume[b];
      assign valu_bank_ok[b] = sram_rsp_free[b] && valu_rsp_free[b] && !valu_rw_hazard[b];
      assign vlsu_bank_ok[b] = sram_rsp_free[b] && !vlsu_rw_hazard[b];

      always_ff @(posedge clock) begin
        if (reset) begin
          valu_buf_valid_q[b] <= 1'b0;
        end else if (valu_buf_valid_q[b]) begin
          if (valu_rsp_consume[b]) valu_buf_valid_q[b] <= 1'b0;
        end else if (valu_sram_rsp[b] && !valu_rsp_consume[b]) begin
          valu_buf_valid_q[b] <= 1'b1;
        end
        if (valu_sram_rsp[b] && !valu_rsp_consume[b]) valu_buf_rdata_q[b] <= vrf_rsp_rdata[b];
      end

      `RAPT_SVA(clock, reset, VPU_ARB_NO_VALU_BUF_OVERFLOW,
                !(valu_buf_valid_q[b] && valu_sram_rsp[b]))
    end

    wire vlsu_rd_atomic = (Banks > 1) && (&vlsu_rd_valid);
    wire vlsu_atomic_go = vlsu_rd_atomic && (&vlsu_bank_ok)
        && (!valu_want_rd || vlsu_wins_conflict);
    wire valu_atomic_go = valu_rd_atomic && (&valu_bank_ok) && !vlsu_wins_conflict;

    for (genvar b = 0; b < Banks; b++) begin : g_read_arb
      always_comb begin
        if (vlsu_rd_atomic) begin
          vlsu_rd_grant[b] = vlsu_atomic_go;
          valu_rd_grant[b] = valu_rd_atomic ? valu_atomic_go
              : !vlsu_atomic_go && valu_rd_valid[b] && valu_bank_ok[b];
        end else if (valu_rd_atomic) begin
          valu_rd_grant[b] = valu_atomic_go;
          vlsu_rd_grant[b] = !valu_atomic_go && vlsu_rd_valid[b] && vlsu_bank_ok[b];
        end else begin
          if (valu_rd_valid[b] && vlsu_rd_valid[b]) begin
            vlsu_rd_grant[b] = vlsu_wins_conflict && vlsu_bank_ok[b];
            valu_rd_grant[b] = !vlsu_rd_grant[b] && valu_bank_ok[b];
          end else if (valu_rd_valid[b]) begin
            valu_rd_grant[b] = valu_bank_ok[b];
            vlsu_rd_grant[b] = 1'b0;
          end else begin
            valu_rd_grant[b] = 1'b0;
            vlsu_rd_grant[b] = vlsu_rd_valid[b] && vlsu_bank_ok[b];
          end
        end
      end

      assign vrf_rd_valid[b] = valu_rd_grant[b] || vlsu_rd_grant[b];
      assign vrf_rd_row[b] = vlsu_rd_grant[b] ? vlsu_rd_row[b] : valu_rd_row[b];
      assign valu_rd_ready[b] = valu_rd_valid[b] ? (valu_rd_grant[b] && vrf_rd_ready[b])
          : (valu_bank_ok[b] && !vlsu_rd_grant[b]);
      assign vlsu_rd_ready[b] = vlsu_rd_valid[b] ? (vlsu_rd_grant[b] && vrf_rd_ready[b])
          : (vlsu_bank_ok[b] && !valu_rd_grant[b]);
      assign valu_rd_fire[b] = valu_rd_grant[b] && vrf_rd_ready[b];
      assign vlsu_rd_fire[b] = vlsu_rd_grant[b] && vrf_rd_ready[b];

      always_ff @(posedge clock) begin
        if (reset) rd_owner_q[b] <= 1'b0;
        else if (valu_rd_fire[b]) rd_owner_q[b] <= 1'b0;
        else if (vlsu_rd_fire[b]) rd_owner_q[b] <= 1'b1;
      end

      `RAPT_SVA(clock, reset, VPU_ARB_NO_DUAL_RD_GRANT, !(valu_rd_fire[b] && vlsu_rd_fire[b]))
      `RAPT_SVA(clock, reset, VPU_ARB_NO_WAW_SKID_BYPASS,
                !(valu_wr_sel[b] && skid_valid_q[b] && skid_row_q[b] == valu_wr_row[b]))
      `RAPT_SVA(clock, reset, VPU_ARB_NO_SAME_ADDR_RW,
                !(vrf_rd_valid[b] && vrf_rd_ready[b] && vrf_wr_valid[b] && vrf_wr_ready[b]
                  && vrf_rd_row[b] == vrf_wr_row[b]))
    end

    always_ff @(posedge clock) begin
      if (reset) last_rd_vlsu_q <= 1'b0;
      else if (valu_want_rd && vlsu_want_rd) last_rd_vlsu_q <= |vlsu_rd_fire;
    end

    if (Banks > 1) begin : g_atomic_sva
      `RAPT_SVA_IMPLY(clock, reset, VPU_ARB_ATOMIC_VALU_RD, valu_rd_atomic,
                      valu_rd_fire[0] == valu_rd_fire[1])
      `RAPT_SVA_IMPLY(clock, reset, VPU_ARB_NO_RSP_DROP_WR_STALL,
                      (|valu_rsp_valid) && valu_rsp_needs_wr && !(&valu_wr_ready),
                      !(|valu_rsp_consume))
      `RAPT_SVA_IMPLY(clock, reset, VPU_ARB_NO_RSP_DROP_RD_STALL,
                      (|valu_rsp_valid) && valu_rsp_needs_rd && valu_rd_atomic && !(&valu_rd_ready),
                      !(|valu_rsp_consume))
    end
  end
endmodule
