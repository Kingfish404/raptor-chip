`include "rapt.svh"
`include "rapt_if.svh"

module rapt_csr_aux #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit HypEn64 = rapt_pkg::HypervisorEnable && (XLEN == 64)
) (
    input logic clock,
    input logic reset,
    input logic write_csr,
    input logic debug_access,
    input logic debug_enable,
    input logic [11:0] eff_raddr,
    input logic [11:0] eff_waddr,
    input logic [XLEN-1:0] csr_wdata,
    input logic [1:0] priv_mode,
    input logic virt_q,
    input logic mcountinhibit_hpm3,
    input logic mcounteren_hpm3,
    input logic hcounteren_hpm3,
    input logic fence_retired,
    output logic aux_read_hit,
    output logic [XLEN-1:0] aux_rdata,
    output logic hpm3_overflow_pulse,
    output logic [1:0] trigger_enable,
    output logic [1:0][`RAPT_PC_BITS_OF(XLEN)-1:0] trigger_pc,
    output logic [3:0] mstateen_se0,
    output logic mstateen0_envcfg,
    output logic [3:0] hstateen_se0,
    output logic hstateen0_envcfg
);
  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] wdata64 = 64'(csr_wdata);
  /* verilator lint_on UNUSEDSIGNAL */

  // Debug trigger registers (mcontrol6 execute match).
  logic trigger_select;
  logic [1:0][XLEN-1:0] trigger_data;
  logic [1:0][5:0] trigger_mode;  // VS, VU, M, S, U, execute
  wire [XLEN-1:0] trigger_control = (XLEN'(6) << (XLEN - 4)) | (XLEN'(1) << (XLEN - 5))
      | (HypEn64 ? (XLEN'(trigger_mode[trigger_select][5:4]) << 23) : '0)
      | (XLEN'(1) << 12) | (XLEN'(trigger_mode[trigger_select][3]) << 6)
      | (XLEN'(trigger_mode[trigger_select][2:0]) << 2);

  always_ff @(posedge clock) begin
    if (reset) begin
      trigger_select <= 1'b0;
      trigger_mode   <= '0;
      trigger_data   <= '0;
    end else if (write_csr) begin
      // Retain the last legal index when the debugger enumerates past it.
      if (eff_waddr == 12'h7a0 && csr_wdata <= 1) trigger_select <= csr_wdata[0];
      if (debug_access && eff_waddr == 12'h7a1)
        trigger_mode[trigger_select] <= csr_wdata[XLEN-1-:4] == 6 ? {
          HypEn64 ? csr_wdata[24:23] : 2'b00,
          csr_wdata[6],
          csr_wdata[4:2]
        } : '0;
      if (debug_access && eff_waddr == 12'h7a2) trigger_data[trigger_select] <= csr_wdata;
    end
  end

  for (genvar t = 0; t < 2; t++) begin : g_trigger
    localparam int PcBits = `RAPT_PC_BITS_OF(XLEN);
    wire [PcBits-1:0] pc = PcBits'(trigger_data[t]);
    wire mode_enabled = virt_q
        ? (priv_mode == `RAPT_PRIV_S ? trigger_mode[t][5] : trigger_mode[t][4])
        : (priv_mode == `RAPT_PRIV_M ? trigger_mode[t][3]
           : priv_mode == `RAPT_PRIV_S ? trigger_mode[t][2] : trigger_mode[t][1]);
    assign trigger_enable[t] = debug_enable && mode_enabled && trigger_mode[t][0]
        && trigger_data[t] == `RAPT_PC_SEXT(XLEN, pc);
    assign trigger_pc[t] = pc;
  end

  // Sscofpmf HPM3 counter/event/overflow and Smstateen state-enable CSRs.
  localparam logic [4:0] HpmEvent3InhMask = HypEn64 ? 5'b11111 : 5'b11100;
  logic [63:0] mhpmcounter3_q;
  logic mhpmevent3_of_q;
  logic [4:0] mhpmevent3_inh_q;
  logic [7:0] mhpmevent3_sel_q;
  logic [63:0] mhpmevent3_val;
  logic hpm3_inhibited, hpm3_inc, scountovf_en;
  logic [3:0] mstateen_se0_q, hstateen_se0_q;
  logic mstateen0_envcfg_q, hstateen0_envcfg_q;

  assign mhpmevent3_val = {mhpmevent3_of_q, mhpmevent3_inh_q, 50'b0, mhpmevent3_sel_q};
  assign hpm3_inhibited = (priv_mode == `RAPT_PRIV_M) ? mhpmevent3_inh_q[4]
      : (HypEn64 && virt_q)
        ? ((priv_mode == `RAPT_PRIV_S) ? mhpmevent3_inh_q[1] : mhpmevent3_inh_q[0])
        : ((priv_mode == `RAPT_PRIV_S) ? mhpmevent3_inh_q[3] : mhpmevent3_inh_q[2]);
  assign hpm3_inc = rapt_pkg::SscofpmfEnable && fence_retired
      && (mhpmevent3_sel_q == 8'd1) && !hpm3_inhibited && !mcountinhibit_hpm3;
  assign hpm3_overflow_pulse = hpm3_inc && (&mhpmcounter3_q) && !mhpmevent3_of_q;
  assign scountovf_en = (priv_mode == `RAPT_PRIV_M) ? 1'b1
      : (HypEn64 && virt_q) ? (mcounteren_hpm3 & hcounteren_hpm3) : mcounteren_hpm3;

  assign mstateen_se0 = mstateen_se0_q;
  assign mstateen0_envcfg = mstateen0_envcfg_q;
  assign hstateen_se0 = hstateen_se0_q;
  assign hstateen0_envcfg = hstateen0_envcfg_q;

  always_comb begin
    aux_read_hit = 1'b0;
    aux_rdata = '0;
    case (eff_raddr)
      12'h7a0: begin
        aux_read_hit = 1'b1;
        aux_rdata = XLEN'(trigger_select);
      end
      12'h7a1: begin
        aux_read_hit = 1'b1;
        aux_rdata = trigger_control;
      end
      12'h7a2: begin
        aux_read_hit = 1'b1;
        aux_rdata = trigger_data[trigger_select];
      end
      12'h7a4: begin
        aux_read_hit = 1'b1;
        aux_rdata = XLEN'(32'h0100_0040);
      end
      12'h7a3, 12'h7a5: begin
        aux_read_hit = 1'b1;
        aux_rdata = '0;
      end
      default: begin
        if (rapt_pkg::SscofpmfEnable
            && (eff_raddr == `RAPT_CSR_MHPMCOUNTER3 || eff_raddr == `RAPT_CSR_HPMCOUNTER3)) begin
          aux_read_hit = 1'b1;
          aux_rdata = XLEN'(mhpmcounter3_q[XLEN-1:0]);
        end else if (rapt_pkg::SscofpmfEnable && XLEN == 32
            && (eff_raddr == `RAPT_CSR_MHPMCOUNTER3H || eff_raddr == `RAPT_CSR_HPMCOUNTER3H)) begin
          aux_read_hit = 1'b1;
          aux_rdata = XLEN'(mhpmcounter3_q[63:32]);
        end else if (rapt_pkg::SscofpmfEnable && eff_raddr == `RAPT_CSR_MHPMEVENT3) begin
          aux_read_hit = 1'b1;
          aux_rdata = XLEN'(mhpmevent3_val[XLEN-1:0]);
        end else if (rapt_pkg::SscofpmfEnable && XLEN == 32
            && eff_raddr == `RAPT_CSR_MHPMEVENT3H) begin
          aux_read_hit = 1'b1;
          aux_rdata = XLEN'(mhpmevent3_val[63:32]);
        end else if (rapt_pkg::SscofpmfEnable && eff_raddr == `RAPT_CSR_SCOUNTOVF) begin
          aux_read_hit = 1'b1;
          aux_rdata = (scountovf_en && mhpmevent3_of_q) ? XLEN'(32'h0000_0008) : '0;
        end else if (rapt_pkg::SmstateenEnable && XLEN == 64
            && eff_raddr >= `RAPT_CSR_MSTATEEN0 && eff_raddr <= `RAPT_CSR_MSTATEEN3) begin
          aux_read_hit = 1'b1;
          aux_rdata = (XLEN'(mstateen_se0_q[eff_raddr[1:0]]) << 63)
              | (eff_raddr[1:0] == 2'd0 ? (XLEN'(mstateen0_envcfg_q) << 62) : '0);
        end else if (rapt_pkg::SmstateenEnable && XLEN == 32
            && eff_raddr >= `RAPT_CSR_MSTATEEN0H && eff_raddr <= `RAPT_CSR_MSTATEEN3H) begin
          aux_read_hit = 1'b1;
          aux_rdata = (XLEN'(mstateen_se0_q[eff_raddr[1:0]]) << 31)
              | (eff_raddr[1:0] == 2'd0 ? (XLEN'(mstateen0_envcfg_q) << 30) : '0);
        end else if (HypEn64 && eff_raddr >=
            `RAPT_CSR_HSTATEEN0
            && eff_raddr <= `RAPT_CSR_HSTATEEN3) begin
          aux_read_hit = 1'b1;
          aux_rdata = rapt_pkg::SmstateenEnable
              ? ((XLEN'(hstateen_se0_q[eff_raddr[1:0]] & mstateen_se0_q[eff_raddr[1:0]]) << 63)
                 | (eff_raddr[1:0] == 2'd0
                    ? (XLEN'(hstateen0_envcfg_q & mstateen0_envcfg_q) << 62) : '0))
              : '0;
        end
      end
    endcase
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      mhpmcounter3_q     <= '0;
      mhpmevent3_of_q    <= 1'b0;
      mhpmevent3_inh_q   <= '0;
      mhpmevent3_sel_q   <= '0;
      mstateen_se0_q     <= '0;
      mstateen0_envcfg_q <= 1'b0;
      hstateen_se0_q     <= '0;
      hstateen0_envcfg_q <= 1'b0;
    end else begin
      if (hpm3_inc) begin
        mhpmcounter3_q <= mhpmcounter3_q + 64'd1;
        if (&mhpmcounter3_q && !mhpmevent3_of_q) mhpmevent3_of_q <= 1'b1;
      end
      if (write_csr) begin
        if (rapt_pkg::SscofpmfEnable && eff_waddr == `RAPT_CSR_MHPMCOUNTER3) begin
          if (XLEN == 64) mhpmcounter3_q <= wdata64;
          else mhpmcounter3_q[31:0] <= csr_wdata[31:0];
        end else if (rapt_pkg::SscofpmfEnable && XLEN == 32
            && eff_waddr == `RAPT_CSR_MHPMCOUNTER3H) begin
          mhpmcounter3_q[63:32] <= csr_wdata[31:0];
        end else if (rapt_pkg::SscofpmfEnable && eff_waddr == `RAPT_CSR_MHPMEVENT3) begin
          mhpmevent3_sel_q <= csr_wdata[7:0];
          if (XLEN == 64) begin
            mhpmevent3_of_q  <= wdata64[63];
            mhpmevent3_inh_q <= wdata64[62:58] & HpmEvent3InhMask;
          end
        end else if (rapt_pkg::SscofpmfEnable && XLEN == 32
            && eff_waddr == `RAPT_CSR_MHPMEVENT3H) begin
          mhpmevent3_of_q  <= csr_wdata[31];
          mhpmevent3_inh_q <= csr_wdata[30:26] & HpmEvent3InhMask;
        end else if (rapt_pkg::SmstateenEnable && XLEN == 64
            && eff_waddr >= `RAPT_CSR_MSTATEEN0 && eff_waddr <= `RAPT_CSR_MSTATEEN3) begin
          mstateen_se0_q[eff_waddr[1:0]] <= wdata64[63];
          if (eff_waddr[1:0] == 2'd0) mstateen0_envcfg_q <= wdata64[62];
          // hstateen bits are read-only zero while the matching mstateen bit
          // is clear; drop them so re-enabling mstateen exposes zero.
          if (HypEn64) begin
            hstateen_se0_q[eff_waddr[1:0]] <= hstateen_se0_q[eff_waddr[1:0]] & wdata64[63];
            if (eff_waddr[1:0] == 2'd0) hstateen0_envcfg_q <= hstateen0_envcfg_q & wdata64[62];
          end
        end else if (rapt_pkg::SmstateenEnable && XLEN == 32
            && eff_waddr >= `RAPT_CSR_MSTATEEN0H && eff_waddr <= `RAPT_CSR_MSTATEEN3H) begin
          mstateen_se0_q[eff_waddr[1:0]] <= csr_wdata[31];
          if (eff_waddr[1:0] == 2'd0) mstateen0_envcfg_q <= csr_wdata[30];
        end else if (HypEn64 && rapt_pkg::SmstateenEnable
            && eff_waddr >= `RAPT_CSR_HSTATEEN0 && eff_waddr <= `RAPT_CSR_HSTATEEN3) begin
          hstateen_se0_q[eff_waddr[1:0]] <= wdata64[63] & mstateen_se0_q[eff_waddr[1:0]];
          if (eff_waddr[1:0] == 2'd0) hstateen0_envcfg_q <= wdata64[62] & mstateen0_envcfg_q;
        end
      end
    end
  end
endmodule
