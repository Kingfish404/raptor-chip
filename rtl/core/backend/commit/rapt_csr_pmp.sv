`include "rapt.svh"
`include "rapt_if.svh"

module rapt_csr_pmp #(
    parameter int XLEN = `RAPT_XLEN
) (
    input logic clock,
    input logic reset,
    input logic write_csr,
    input logic [11:0] csr_waddr,
    input logic [11:0] eff_waddr,
    input logic [11:0] eff_raddr,
    input logic [XLEN-1:0] csr_wdata,
    pmp_update_if.out pmp_update,
    output logic pmp_read_hit,
    output logic [XLEN-1:0] pmp_rdata,
    output logic [7:0] pmpcfg_o[`RAPT_PMP_CSR_NUM],
    output logic [`RAPT_PMPADDR_BITS-1:0] pmpaddr_o[`RAPT_PMP_CSR_NUM]
);
  // PMP CSR slots are packed according to XLEN; only RAPT_PMP_NUM are usable.
  // Reserved bits [6:5] of each cfg byte are WARL-zero (mask 8'h9F).
  // pmpaddr is stored in its raw CSR form (byte_addr >> 2).
  localparam int PMPAddrW = `RAPT_PMPADDR_BITS;
  localparam int PMPGrain = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam logic [PMPAddrW-1:0] PMPTorLow = (PMPAddrW'(1) << PMPGrain) - 1;
  localparam logic [PMPAddrW-1:0] PMPNapotLow =
      (PMPAddrW'(1) << (PMPGrain > 0 ? PMPGrain - 1 : 0)) - 1;
  // Match pmp_update_if.IDX_W without a hierarchical constant expression.
  localparam int PMPIndexW = $clog2(`RAPT_PMP_NUM);
  localparam int PMPCheckAddrW = `RAPT_PADDR_BITS - 2;
  localparam logic [11:0] PMPAddrBase = `RAPT_CSR_PMPADDR0;
  localparam logic [11:0] PMPAddrLast = `RAPT_CSR_PMPADDR15;
  // Only pmpcfg0-3 / pmpaddr0-15 are decoded (4-bit slot index), so more
  // usable entries would alias onto the decoded slots.
  if (`RAPT_PMP_NUM < 1 || `RAPT_PMP_NUM > 16 || `RAPT_PMP_NUM > `RAPT_PMP_CSR_NUM)
  begin : g_invalid_pmp_num
    $error("rapt_csr_pmp decodes at most 16 PMP entries (RAPT_PMP_NUM=%0d)", `RAPT_PMP_NUM);
  end

  // Legalize reserved W=1/R=0 to no permissions, preserving mode and lock.
  // Storage and distributed permission replicas must receive the same byte.
  function automatic logic [7:0] legalize_pmpcfg(input logic [7:0] raw);
    logic [7:0] value;
    value = raw & 8'h9f;
    if (PMPGrain > 0 && value[`RAPT_PMPCFG_A_] == `RAPT_PMP_A_NA4)
      value[`RAPT_PMPCFG_A_] = `RAPT_PMP_A_OFF;
    if (!value[0] && value[1]) value[2:0] = 3'b000;
    return value;
  endfunction

  logic [XLEN-1:0] pmpcfg_legal_wdata;
  for (genvar lane = 0; lane < XLEN / 8; lane++) begin : g_pmpcfg_legal
    assign pmpcfg_legal_wdata[lane*8+:8] = legalize_pmpcfg(csr_wdata[lane*8+:8]);
  end

  logic [7:0] pmpcfg_q[`RAPT_PMP_NUM];
  logic [PMPAddrW-1:0] pmpaddr_q[`RAPT_PMP_NUM];
  logic [7:0] pmpcfg_r[`RAPT_PMP_CSR_NUM];
  logic [PMPAddrW-1:0] pmpaddr_r[`RAPT_PMP_CSR_NUM];
  for (genvar i = 0; i < `RAPT_PMP_CSR_NUM; i++) begin : g_pmp_view
    if (i < `RAPT_PMP_NUM) begin : g_impl
      assign pmpcfg_r[i]  = pmpcfg_q[i];
      assign pmpaddr_r[i] = pmpaddr_q[i];
    end else begin : g_roz
      assign pmpcfg_r[i]  = '0;
      assign pmpaddr_r[i] = '0;
    end
    assign pmpcfg_o[i]  = pmpcfg_r[i];
    assign pmpaddr_o[i] = pmpaddr_r[i];
  end

  // A locked TOR entry also protects the preceding address (its lower bound).
  function automatic logic pmp_addr_locked(input logic [3:0] index);
    return pmpcfg_r[index][`RAPT_PMPCFG_L_]
        || ((index < 4'(`RAPT_PMP_NUM - 1))
            && pmpcfg_r[index + 4'd1][`RAPT_PMPCFG_L_]
            && (pmpcfg_r[index + 4'd1][`RAPT_PMPCFG_A_] == `RAPT_PMP_A_TOR));
  endfunction

  // PMP CSR reads. RV32: pmpcfg0..3 each packs 4 cfg bytes (entries 4*i..4*i+3).
  // RV64: pmpcfg0 packs entries 0..7 (8 bytes), pmpcfg2 packs entries 8..15;
  //       pmpcfg1/pmpcfg3 are illegal (rejected before CSR execution).
  // Upper read-only-zero slots are supplied by g_roz.
  always_comb begin
    pmp_read_hit = 1'b0;
    pmp_rdata = '0;
    if (eff_raddr == `RAPT_CSR_PMPCFG0) begin
      pmp_read_hit = 1'b1;
      pmp_rdata = (XLEN == 64)
          ? XLEN'({pmpcfg_r[7], pmpcfg_r[6], pmpcfg_r[5], pmpcfg_r[4],
                   pmpcfg_r[3], pmpcfg_r[2], pmpcfg_r[1], pmpcfg_r[0]})
          : XLEN'({pmpcfg_r[3], pmpcfg_r[2], pmpcfg_r[1], pmpcfg_r[0]});
    end else if (eff_raddr == `RAPT_CSR_PMPCFG1) begin
      pmp_read_hit = 1'b1;
      pmp_rdata = (XLEN == 64) ? '0
          : XLEN'({pmpcfg_r[7], pmpcfg_r[6], pmpcfg_r[5], pmpcfg_r[4]});
    end else if (eff_raddr == `RAPT_CSR_PMPCFG2) begin
      pmp_read_hit = 1'b1;
      pmp_rdata = (XLEN == 64)
          ? XLEN'({pmpcfg_r[15], pmpcfg_r[14], pmpcfg_r[13], pmpcfg_r[12],
                   pmpcfg_r[11], pmpcfg_r[10], pmpcfg_r[9],  pmpcfg_r[8]})
          : XLEN'({pmpcfg_r[11], pmpcfg_r[10], pmpcfg_r[9], pmpcfg_r[8]});
    end else if (eff_raddr == `RAPT_CSR_PMPCFG3) begin
      pmp_read_hit = 1'b1;
      pmp_rdata = (XLEN == 64) ? '0
          : XLEN'({pmpcfg_r[15], pmpcfg_r[14], pmpcfg_r[13], pmpcfg_r[12]});
    end else if (eff_raddr >= PMPAddrBase && eff_raddr <= PMPAddrLast) begin
      // Read masking never changes the underlying bit G-1, which must
      // survive NAPOT -> TOR/OFF -> NAPOT without an address write.
      pmp_read_hit = 1'b1;
      if (int'(eff_raddr[3:0]) >= `RAPT_PMP_NUM) pmp_rdata = '0;
      else if (pmpcfg_r[eff_raddr[3:0]][4])
        pmp_rdata = XLEN'(pmpaddr_r[eff_raddr[3:0]]) | XLEN'(PMPNapotLow);
      else pmp_rdata = XLEN'(pmpaddr_r[eff_raddr[3:0]]) & ~XLEN'(PMPTorLow);
    end
  end

  // Incremental PMP update command. Consumers keep local decoded state; only
  // accepted writes toggle this core-wide bus.
  always_comb begin
    automatic int cfg_base;
    automatic int cfg_count;
    automatic logic cfg_write;
    automatic logic [3:0] pidx;
    automatic logic addr_locked;

    pmp_update.addr_we    = 1'b0;
    pmp_update.addr_idx   = '0;
    pmp_update.raw_addr   = '0;
    pmp_update.napot_mask = '0;
    pmp_update.cfg_we     = '0;
    pmp_update.cfg_r      = '0;
    pmp_update.cfg_w      = '0;
    pmp_update.cfg_x      = '0;
    pmp_update.cfg_l      = '0;
    pmp_update.mode_off   = '0;
    pmp_update.mode_tor   = '0;
    pmp_update.mode_na4   = '0;
    pmp_update.mode_napot = '0;

    cfg_base  = 0;
    cfg_count = 0;
    cfg_write = 1'b0;
    unique case (csr_waddr)
      `RAPT_CSR_PMPCFG0: begin
        cfg_write = 1'b1;
        cfg_count = (XLEN == 64) ? 8 : 4;
      end
      `RAPT_CSR_PMPCFG1: begin
        cfg_write = (XLEN == 32);
        cfg_base  = 4;
        cfg_count = 4;
      end
      `RAPT_CSR_PMPCFG2: begin
        cfg_write = 1'b1;
        cfg_base  = 8;
        cfg_count = (XLEN == 64) ? 8 : 4;
      end
      `RAPT_CSR_PMPCFG3: begin
        cfg_write = (XLEN == 32);
        cfg_base  = 12;
        cfg_count = 4;
      end
      default: begin
      end
    endcase

    if (write_csr && cfg_write) begin
      for (int i = 0; i < `RAPT_PMP_NUM; i++) begin
        if (i >= cfg_base && i < cfg_base + cfg_count && !pmpcfg_r[i][`RAPT_PMPCFG_L_]) begin
          pmp_update.cfg_we[i]     = 1'b1;
          pmp_update.cfg_r[i]      = pmpcfg_legal_wdata[(i-cfg_base)*8+`RAPT_PMPCFG_R_];
          pmp_update.cfg_w[i]      = pmpcfg_legal_wdata[(i-cfg_base)*8+`RAPT_PMPCFG_W_];
          pmp_update.cfg_x[i]      = pmpcfg_legal_wdata[(i-cfg_base)*8+`RAPT_PMPCFG_X_];
          pmp_update.cfg_l[i]      = pmpcfg_legal_wdata[(i-cfg_base)*8+`RAPT_PMPCFG_L_];
          pmp_update.mode_off[i]   = (pmpcfg_legal_wdata[(i-cfg_base)*8+3+:2] == `RAPT_PMP_A_OFF);
          pmp_update.mode_tor[i]   = (pmpcfg_legal_wdata[(i-cfg_base)*8+3+:2] == `RAPT_PMP_A_TOR);
          pmp_update.mode_na4[i]   = (pmpcfg_legal_wdata[(i-cfg_base)*8+3+:2] == `RAPT_PMP_A_NA4);
          pmp_update.mode_napot[i] = (pmpcfg_legal_wdata[(i-cfg_base)*8+3+:2] == `RAPT_PMP_A_NAPOT);
        end
      end
    end

    pidx = csr_waddr[3:0];
    addr_locked = pmp_addr_locked(pidx);
    if (write_csr && csr_waddr >= PMPAddrBase && csr_waddr <= PMPAddrLast && int'(pidx) <
        `RAPT_PMP_NUM
        && !addr_locked) begin
      pmp_update.addr_we    = 1'b1;
      pmp_update.addr_idx   = PMPIndexW'(pidx);
      pmp_update.raw_addr   = csr_wdata[PMPCheckAddrW-1:0];
      // Predecode the NAPOT interpretation even while OFF/TOR is selected.
      // A later mode-only write can then reuse the preserved address state.
      pmp_update.napot_mask = (pmp_update.raw_addr | PMPCheckAddrW'(PMPNapotLow))
          ^ ((pmp_update.raw_addr | PMPCheckAddrW'(PMPNapotLow)) + PMPCheckAddrW'(1));
    end
    // Even an ignored (locked or unimplemented) PMP write invalidates cached
    // data-access verdicts. Refresh entry zero unchanged to carry that event
    // over the existing update interface without weakening its lock semantics.
    if (write_csr && !pmp_update.addr_we && !(|pmp_update.cfg_we)
        && ((csr_waddr >= `RAPT_CSR_PMPCFG0 && csr_waddr <= `RAPT_CSR_PMPCFG3)
            || (csr_waddr >= PMPAddrBase && csr_waddr <= PMPAddrLast))) begin
      pmp_update.cfg_we[0]     = 1'b1;
      pmp_update.cfg_r[0]      = pmpcfg_r[0][`RAPT_PMPCFG_R_];
      pmp_update.cfg_w[0]      = pmpcfg_r[0][`RAPT_PMPCFG_W_];
      pmp_update.cfg_x[0]      = pmpcfg_r[0][`RAPT_PMPCFG_X_];
      pmp_update.cfg_l[0]      = pmpcfg_r[0][`RAPT_PMPCFG_L_];
      pmp_update.mode_off[0]   = pmpcfg_r[0][4:3] == `RAPT_PMP_A_OFF;
      pmp_update.mode_tor[0]   = pmpcfg_r[0][4:3] == `RAPT_PMP_A_TOR;
      pmp_update.mode_na4[0]   = pmpcfg_r[0][4:3] == `RAPT_PMP_A_NA4;
      pmp_update.mode_napot[0] = pmpcfg_r[0][4:3] == `RAPT_PMP_A_NAPOT;
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      for (int i = 0; i < `RAPT_PMP_NUM; i++) begin
        pmpcfg_q[i]  <= '0;
        pmpaddr_q[i] <= '0;
      end
    end else if (write_csr) begin
      if (eff_waddr == `RAPT_CSR_PMPCFG0) begin
        // pmpcfg0: RV32 packs entries 0..3 (4 bytes); RV64 packs entries 0..7 (8 bytes).
        // L-bit locked cfgs ignore further writes (until reset).
        for (int pi = 0; pi < (XLEN == 64 ? 8 : 4); pi++) begin
          if (pi < `RAPT_PMP_NUM && !pmpcfg_r[pi][`RAPT_PMPCFG_L_]) begin
            pmpcfg_q[pi] <= legalize_pmpcfg(csr_wdata[pi*8+:8]);
          end
        end
      end else if (eff_waddr == `RAPT_CSR_PMPCFG1 && XLEN == 32) begin
        for (int pi = 0; pi < 4; pi++) begin
          if (pi + 4 < `RAPT_PMP_NUM && !pmpcfg_r[pi+4][`RAPT_PMPCFG_L_]) begin
            pmpcfg_q[pi+4] <= legalize_pmpcfg(csr_wdata[pi*8+:8]);
          end
        end
      end else if (eff_waddr == `RAPT_CSR_PMPCFG2) begin
        for (int pi = 0; pi < (XLEN == 64 ? 8 : 4); pi++) begin
          if (pi + 8 < `RAPT_PMP_NUM && !pmpcfg_r[pi+8][`RAPT_PMPCFG_L_]) begin
            pmpcfg_q[pi+8] <= legalize_pmpcfg(csr_wdata[pi*8+:8]);
          end
        end
      end else if (eff_waddr == `RAPT_CSR_PMPCFG3 && XLEN == 32) begin
        for (int pi = 0; pi < 4; pi++) begin
          if (pi + 12 < `RAPT_PMP_NUM && !pmpcfg_r[pi+12][`RAPT_PMPCFG_L_]) begin
            pmpcfg_q[pi+12] <= legalize_pmpcfg(csr_wdata[pi*8+:8]);
          end
        end
      end else if (eff_waddr >= PMPAddrBase && eff_waddr <= PMPAddrLast) begin
        // pmpaddr[i] writable unless entry i is locked OR the next entry
        // is locked AND its A-mode is TOR (entry i then forms TOR's lower bound).
        automatic logic [3:0] pidx = eff_waddr[3:0];
        for (int pi = 0; pi < `RAPT_PMP_NUM; pi++) begin
          if (pidx == 4'(pi) && !pmp_addr_locked(pidx)) begin
            pmpaddr_q[pi] <= csr_wdata[PMPAddrW-1:0];
          end
        end
      end
    end
  end
endmodule
