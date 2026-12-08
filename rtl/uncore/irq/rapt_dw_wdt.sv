`include "rapt.svh"
`include "rapt_soc.svh"
`include "rapt_soc_if.svh"

// rapt_dw_wdt -- Cluster-shared Synopsys DesignWare APB Watchdog
// (`snps,dw-wdt`) with a cold-reset Sticky Flight Recorder for post-mortem
// hang triage.
//
// Mainline Linux (`drivers/watchdog/dw_wdt.c`) register map (0x000..0x0FC):
//   0x00 WDT_CR            (R/W: [0]=EN, [1]=RMOD, [4:2]=RPL)
//   0x04 WDT_TORR          (R/W: [3:0]=TOP, [7:4]=TOP_INIT; period = 2^(16+TOP))
//   0x08 WDT_CCVR          (RO:  current 32-bit down-counter)
//   0x0C WDT_CRR           (WO:  write 0x76 to restart counter and clear IRQ)
//   0x10 WDT_STAT          (RO:  [0]=pretimeout IRQ status)
//   0x14 WDT_EOI           (RO:  read clears pretimeout IRQ)
//   0xF4 WDT_COMP_PARAMS_1 (RO:  fixed-TOP, 32-bit counter, 32-bit APB)
//   0xF8 WDT_COMP_VERSION  (RO:  0x3130392a, "109*")
//   0xFC WDT_COMP_TYPE     (RO:  0x44570120)
//
// Sticky Flight Recorder (0x100..0x134, cleared only by cold_reset_i or W1C):
//   0x100 FR_MAGIC          (RO: "RFR1" = 0x52465231)
//   0x104 FR_STATUS         (R/W: [0]=wdt_rst, [1]=wb_err, [2]=ever_committed,
//                            [3]=live_wb_err, [7:4]=snap_cause,
//                            [15:8]=wdt_rst_cnt, [23:16]=wb_err_cnt;
//                            write bit 31=1 to clear sticky fields)
//   0x108 FR_LIVE_COMMIT_LO (RO: live commit_fire_i count [31:0])
//   0x10C FR_LIVE_COMMIT_HI (RO: live commit_fire_i count [63:32])
//   0x110 FR_LIVE_IDLE_CYC  (RO: cycles since last commit_fire_i, saturating)
//   0x114 FR_LIVE_UPTIME_LO (RO: cycles since last reset [31:0])
//   0x118 FR_LIVE_UPTIME_HI (RO: cycles since last reset [63:32])
//   0x120 FR_SNAP_COMMIT_LO (RO: sticky commit count [31:0] at fault)
//   0x124 FR_SNAP_COMMIT_HI (RO: sticky commit count [63:32] at fault)
//   0x128 FR_SNAP_IDLE_CYC  (RO: sticky idle cycles at fault)
//   0x12C FR_SNAP_UPTIME_LO (RO: sticky uptime [31:0] at fault)
//   0x130 FR_SNAP_UPTIME_HI (RO: sticky uptime [63:32] at fault)
//   0x134 FR_SNAP_WDT_CFG   (RO: sticky {torr_q, 3'b0, rpl_q, rmod_q, en_q})
//   0x138 FR_TICK_DIV       (RO: configured WDT prescaler TickDiv)
module rapt_dw_wdt #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int MinTopShift = 16,
    parameter int MinResetCycles = 256,
    parameter int TickDiv = 1
) (
    input logic clock,
    input logic reset,
    input logic cold_reset_i,
    input logic pause_i,
    input logic commit_fire_i,
    input logic writeback_error_i,

    wdt_bus_if.slave wdt_bus
);
  localparam logic [31:0] CompParams1 = 32'h10ff_1e40;
  localparam logic [31:0] CompVersion = 32'h3130_392a;
  localparam logic [31:0] CompType    = 32'h4457_0120;
  localparam logic [31:0] FrMagic     = 32'h5246_5231;
  localparam logic [ 7:0] KickMagic   = 8'h76;
  localparam int          PulseW      = (MinResetCycles > 256) ? $clog2(MinResetCycles + 1) : 9;
  localparam int          DivW        = (TickDiv > 1) ? $clog2(TickDiv) : 1;

  // WDT registers (reset on warm/core reset).
  logic            en_q;
  logic            rmod_q;
  logic [2:0]      rpl_q;
  logic [7:0]      torr_q;
  logic [31:0]     cnt_q;
  logic [DivW-1:0] div_cnt_q;
  logic            irq_q;
  logic            wdt_fired_q;

  // Live telemetry counters (reset on warm/core reset).
  logic [63:0] commit_cnt_q;
  logic [31:0] commit_idle_q;
  logic [63:0] uptime_q;
  logic        wb_err_prev_q;

  // Reset pulse stretcher & Sticky Flight Recorder (reset ONLY on cold_reset_i).
  logic [PulseW-1:0] reset_pulse_q;
  logic        wdt_reset_req_q;
  logic        sticky_wdt_reset_q;
  logic        sticky_wb_err_q;
  logic        sticky_ever_committed_q;
  logic [3:0]  snap_cause_q;
  logic [7:0]  wdt_reset_cnt_q;
  logic [7:0]  wb_err_cnt_q;
  logic [63:0] snap_commit_q;
  logic [31:0] snap_idle_q;
  logic [63:0] snap_uptime_q;
  logic [15:0] snap_wdt_cfg_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire [XLEN-1:0]   araddr_all = wdt_bus.araddr;
  wire [XLEN-1:0]   awaddr_all = wdt_bus.awaddr;
  wire [XLEN-1:0]   wdata_all  = wdt_bus.wdata;
  wire [XLEN/8-1:0] wstrb_all  = wdt_bus.wstrb;
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [31:0] timeout_value(input logic [3:0] top);
    int shift;
    shift = MinTopShift + int'(top);
    if (shift >= 31) return 32'h7fff_ffff;
    return (32'd1 << shift) - 32'd1;
  endfunction

  function automatic logic [PulseW-1:0] pulse_value(input logic [2:0] rpl);
    int cycles;
    cycles = 1 << (int'(rpl) + 1);
    if (cycles < MinResetCycles) cycles = MinResetCycles;
    return PulseW'(cycles);
  endfunction

  wire [9:0] r_word_addr = araddr_all[11:2];
  wire [9:0] w_word_addr = awaddr_all[11:2];
  wire [31:0] wdata32 = wdata_all[31:0];
  wire wr_lo = wdt_bus.wvalid && wstrb_all[0];
  wire wr_hi = wdt_bus.wvalid && wstrb_all[3];

  wire kick_write = wr_lo && (w_word_addr == 10'h003) && (wdata32[7:0] == KickMagic);
  wire cr_write   = wr_lo && (w_word_addr == 10'h000);
  wire torr_write = wr_lo && (w_word_addr == 10'h001);
  wire eoi_read   = wdt_bus.ar_commit && (r_word_addr == 10'h005);
  wire fr_clear   = wr_hi && (w_word_addr == 10'h041) && wdata32[31];

  wire [3:0] next_top = torr_write ? wdata32[3:0] : torr_q[3:0];
  wire wdt_tick = (TickDiv <= 1) ? 1'b1 : (div_cnt_q == DivW'(TickDiv - 1));
  wire wdt_expire = !reset && en_q && !pause_i && wdt_tick && !kick_write && (cnt_q == 32'd0);
  wire wdt_hard_reset_fire = wdt_expire && (!rmod_q || irq_q) && !wdt_fired_q;
  wire wb_err_rise = !reset && writeback_error_i && !wb_err_prev_q;

  assign wdt_bus.irq = irq_q;
  assign wdt_bus.reset_req = wdt_reset_req_q;

  logic [31:0] rdata32;
  always_comb begin
    case (r_word_addr)
      10'h000: rdata32 = {27'd0, rpl_q, rmod_q, en_q};
      10'h001: rdata32 = {24'd0, torr_q};
      10'h002: rdata32 = cnt_q;
      10'h004: rdata32 = {31'd0, irq_q};
      10'h005: rdata32 = 32'd0;
      10'h03d: rdata32 = CompParams1;
      10'h03e: rdata32 = CompVersion;
      10'h03f: rdata32 = CompType;
      10'h040: rdata32 = FrMagic;
      10'h041: begin
        rdata32 = {
          8'd0,
          wb_err_cnt_q,
          wdt_reset_cnt_q,
          snap_cause_q,
          writeback_error_i,
          sticky_ever_committed_q,
          sticky_wb_err_q,
          sticky_wdt_reset_q
        };
      end
      10'h042: rdata32 = commit_cnt_q[31:0];
      10'h043: rdata32 = commit_cnt_q[63:32];
      10'h044: rdata32 = commit_idle_q;
      10'h045: rdata32 = uptime_q[31:0];
      10'h046: rdata32 = uptime_q[63:32];
      10'h048: rdata32 = snap_commit_q[31:0];
      10'h049: rdata32 = snap_commit_q[63:32];
      10'h04a: rdata32 = snap_idle_q;
      10'h04b: rdata32 = snap_uptime_q[31:0];
      10'h04c: rdata32 = snap_uptime_q[63:32];
      10'h04d: rdata32 = {16'd0, snap_wdt_cfg_q};
      10'h04e: rdata32 = 32'(TickDiv);
      default: rdata32 = 32'd0;
    endcase
  end

  if (XLEN > 32) begin : g_rdata_pad
    assign wdt_bus.rdata = {{(XLEN - 32) {1'b0}}, rdata32};
  end else begin : g_rdata_exact
    assign wdt_bus.rdata = rdata32;
  end

  // Warm/core reset domain: WDT timer & live telemetry counters.
  always_ff @(posedge clock) begin
    if (reset) begin
      en_q          <= 1'b0;
      rmod_q        <= 1'b0;
      rpl_q         <= 3'd7;
      torr_q        <= 8'hff;
      cnt_q         <= timeout_value(4'hf);
      div_cnt_q     <= '0;
      irq_q         <= 1'b0;
      wdt_fired_q   <= 1'b0;
      commit_cnt_q  <= 64'd0;
      commit_idle_q <= 32'd0;
      uptime_q      <= 64'd0;
      wb_err_prev_q <= 1'b0;
    end else begin
      uptime_q      <= uptime_q + 64'd1;
      wb_err_prev_q <= writeback_error_i;

      if (commit_fire_i) begin
        commit_cnt_q  <= commit_cnt_q + 64'd1;
        commit_idle_q <= 32'd0;
      end else if (!pause_i && commit_idle_q != 32'hffff_ffff) begin
        commit_idle_q <= commit_idle_q + 32'd1;
      end

      if (torr_write) torr_q <= wdata32[7:0];

      if (cr_write) begin
        en_q   <= wdata32[0];
        rmod_q <= wdata32[1];
        rpl_q  <= wdata32[4:2];
        if (!wdata32[0]) begin
          irq_q       <= 1'b0;
          wdt_fired_q <= 1'b0;
          div_cnt_q   <= '0;
        end
      end

      if (kick_write || (cr_write && !en_q && wdata32[0])) begin
        cnt_q       <= timeout_value(next_top);
        div_cnt_q   <= '0;
        irq_q       <= 1'b0;
        wdt_fired_q <= 1'b0;
      end else if (eoi_read) begin
        irq_q <= 1'b0;
        if (en_q && !pause_i) begin
          if (wdt_tick) begin
            div_cnt_q <= '0;
            if (cnt_q != 32'd0) cnt_q <= cnt_q - 32'd1;
          end else begin
            div_cnt_q <= div_cnt_q + DivW'(1);
          end
        end
      end else if (en_q && !pause_i) begin
        if (wdt_tick) begin
          div_cnt_q <= '0;
          if (cnt_q == 32'd0) begin
            if (rmod_q && !irq_q) begin
              irq_q <= 1'b1;
              cnt_q <= timeout_value(torr_q[3:0]);
            end else begin
              wdt_fired_q <= 1'b1;
            end
          end else begin
            cnt_q <= cnt_q - 32'd1;
          end
        end else begin
          div_cnt_q <= div_cnt_q + DivW'(1);
        end
      end
    end
  end

  // Cold-reset domain: WDT reset pulse stretcher & Sticky Flight Recorder.
  always_ff @(posedge clock) begin
    if (cold_reset_i) begin
      reset_pulse_q           <= '0;
      wdt_reset_req_q         <= 1'b0;
      sticky_wdt_reset_q      <= 1'b0;
      sticky_wb_err_q         <= 1'b0;
      sticky_ever_committed_q <= 1'b0;
      snap_cause_q            <= 4'd0;
      wdt_reset_cnt_q         <= 8'd0;
      wb_err_cnt_q            <= 8'd0;
      snap_commit_q           <= 64'd0;
      snap_idle_q             <= 32'd0;
      snap_uptime_q           <= 64'd0;
      snap_wdt_cfg_q          <= 16'd0;
    end else begin
      if (wdt_hard_reset_fire) begin
        reset_pulse_q   <= pulse_value(rpl_q);
        wdt_reset_req_q <= 1'b1;
      end else if (reset_pulse_q > PulseW'(1)) begin
        reset_pulse_q   <= reset_pulse_q - PulseW'(1);
        wdt_reset_req_q <= 1'b1;
      end else begin
        reset_pulse_q   <= '0;
        wdt_reset_req_q <= 1'b0;
      end

      if (!reset && commit_fire_i) begin
        sticky_ever_committed_q <= 1'b1;
      end

      if (!reset && fr_clear) begin
        sticky_wdt_reset_q      <= 1'b0;
        sticky_wb_err_q         <= 1'b0;
        sticky_ever_committed_q <= 1'b0;
        snap_cause_q            <= 4'd0;
        wdt_reset_cnt_q         <= 8'd0;
        wb_err_cnt_q            <= 8'd0;
        snap_commit_q           <= 64'd0;
        snap_idle_q             <= 32'd0;
        snap_uptime_q           <= 64'd0;
        snap_wdt_cfg_q          <= 16'd0;
      end else begin
        if (wb_err_rise) begin
          sticky_wb_err_q <= 1'b1;
          snap_cause_q[1] <= 1'b1;
          if (wb_err_cnt_q != 8'hff) wb_err_cnt_q <= wb_err_cnt_q + 8'd1;
          snap_commit_q  <= commit_cnt_q;
          snap_idle_q    <= commit_idle_q;
          snap_uptime_q  <= uptime_q;
          snap_wdt_cfg_q <= {torr_q, 3'b0, rpl_q, rmod_q, en_q};
        end

        if (wdt_hard_reset_fire) begin
          sticky_wdt_reset_q <= 1'b1;
          snap_cause_q[0]    <= 1'b1;
          if (wdt_reset_cnt_q != 8'hff) wdt_reset_cnt_q <= wdt_reset_cnt_q + 8'd1;
          snap_commit_q  <= commit_cnt_q;
          snap_idle_q    <= commit_idle_q;
          snap_uptime_q  <= uptime_q;
          snap_wdt_cfg_q <= {torr_q, 3'b0, rpl_q, rmod_q, en_q};
        end
      end
    end
  end
endmodule
