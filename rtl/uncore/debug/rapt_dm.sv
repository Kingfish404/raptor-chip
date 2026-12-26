`include "rapt.svh"
`include "rapt_debug_if.svh"

// External debug module. Per-hart control and debug CSRs survive hart selection.
// SBA and halted physical Access Memory share one single-beat AXI master. The
// non-debug reset controller drains the fabric, so outstanding AXI offers must
// survive ndmreset. Reset cancels abstract results, never an accepted bus beat.
module rapt_dm #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PAddrBits = `RAPT_PADDR_BITS,
    parameter int NHARTS = 1,
    parameter bit HartMemory = 1'b0
) (
    input logic clock,
    input logic reset,

    // DMI from DTM
    input  logic        dmi_req,
    input  logic        dmi_wr,
    input  logic [ 6:0] dmi_addr,
    input  logic [31:0] dmi_wdata,
    output logic [31:0] dmi_rdata,
    output logic [ 1:0] dmi_resp,

    // Halted status from the core(s) (level: 1 = ROB drained while haltreq
    // asserted). Drives dmstatus.allhalted/anyhalted and haltsum0.
    input logic [NHARTS-1:0]          halted_i,
    input logic                       hart_reset_i,
    input logic                       hart_unavailable_i,
    // Resume PC at the halt boundary (= npc of the youngest committed
    // instruction). Captured into dpc on the halted_i rising edge.
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [NHARTS-1:0][XLEN-1:0] halt_pc_i,                  // bit 0 is hardwired zero in dpc
    /* verilator lint_on UNUSEDSIGNAL */
    rapt_debug_if.dm            debug,

    // Halt/resume/reset request lines to the cluster.
    output logic [NHARTS-1:0] haltreq_o,
    output logic [NHARTS-1:0] resumereq_o,
    output logic              ndmreset_o,

    // Debug GPR bus to the core (committed view + write port). Caller-side
    // (rapt_prf) must hold halted_i before honouring `dbg_gpr_we_o`.
    // Combinational response to dbg_gpr_addr_o; no extra command cycle.
    input  logic [XLEN-1:0] dbg_gpr_rdata_i,
    output logic            dbg_gpr_we_o,
    output logic [     4:0] dbg_gpr_addr_o,
    output logic [XLEN-1:0] dbg_gpr_wdata_o,

    // Independent AXI4 master. Flat ports keep standalone DM probes compatible.
    output logic [XLEN-1:0] sb_axi_araddr,
    output logic [3:0] sb_axi_arid,
    output logic [7:0] sb_axi_arlen,
    output logic [2:0] sb_axi_arsize,
    output logic [1:0] sb_axi_arburst,
    output logic [3:0] sb_axi_arcache,
    output logic sb_axi_arvalid,
    input logic sb_axi_arready,
    input logic [XLEN-1:0] sb_axi_rdata,
    input logic [1:0] sb_axi_rresp,
    input logic sb_axi_rlast,
    input logic sb_axi_rvalid,
    output logic sb_axi_rready,
    output logic [XLEN-1:0] sb_axi_awaddr,
    output logic [3:0] sb_axi_awid,
    output logic [7:0] sb_axi_awlen,
    output logic [2:0] sb_axi_awsize,
    output logic [1:0] sb_axi_awburst,
    output logic [3:0] sb_axi_awcache,
    output logic sb_axi_awvalid,
    input logic sb_axi_awready,
    output logic [XLEN-1:0] sb_axi_wdata,
    output logic [XLEN/8-1:0] sb_axi_wstrb,
    output logic sb_axi_wlast,
    output logic sb_axi_wvalid,
    input logic sb_axi_wready,
    input logic [1:0] sb_axi_bresp,
    input logic sb_axi_bvalid,
    output logic sb_axi_bready
);

  localparam logic [6:0] AddrData0 = 7'h04;
  localparam logic [6:0] AddrData1 = 7'h05;
  localparam logic [6:0] AddrData2 = 7'h06;
  localparam logic [6:0] AddrData3 = 7'h07;
  localparam logic [6:0] AddrAbstractauto = 7'h18;
  localparam int DataCount = 2 * XLEN / 32;
  localparam logic [6:0] AddrDmcontrol = 7'h10;
  localparam logic [6:0] AddrDmstatus = 7'h11;
  localparam logic [6:0] AddrHartinfo = 7'h12;
  localparam logic [6:0] AddrAbstractcs = 7'h16;
  localparam logic [6:0] AddrCommand = 7'h17;

  localparam logic [6:0] AddrSbcs = 7'h38;
  localparam logic [6:0] AddrSbaddress0 = 7'h39;
  localparam logic [6:0] AddrSbaddress1 = 7'h3a;
  localparam logic [6:0] AddrSbdata0 = 7'h3c;
  localparam logic [6:0] AddrSbdata1 = 7'h3d;
  localparam logic [6:0] AddrHaltsum0 = 7'h40;

  localparam int HartIdxW = (NHARTS <= 1) ? 1 : $clog2(NHARTS);

  // ----------------------------------------------------------
  // State
  // ----------------------------------------------------------
  logic [3:0] hartsel_q;
  wire [3:0] hartsel_eff = (NHARTS > 1) ? hartsel_q : 4'd0;
  wire hartsel_valid = (int'(hartsel_eff) < NHARTS);
  wire [HartIdxW-1:0] hartsel_idx = hartsel_valid ? hartsel_eff[HartIdxW-1:0] : '0;

  logic [NHARTS-1:0] haltreq_vec_q;
  logic [NHARTS-1:0] dm_halt_vec_q;
  logic [NHARTS-1:0] halted_prev_vec_q;
  logic [NHARTS-1:0] resumereq_vec_q;
  logic [NHARTS-1:0] resume_pending_vec_q;
  logic [NHARTS-1:0] resumeack_vec_q;
  logic [NHARTS-1:0] havereset_vec_q;
  logic [NHARTS-1:0] resethaltreq_vec_q;
  logic [NHARTS-1:0] reset_halt_vec_q;

  logic dmactive_q, ndmreset_q;
  wire havereset_q = hartsel_valid && havereset_vec_q[hartsel_idx];
  wire resumeack_q = hartsel_valid && resumeack_vec_q[hartsel_idx];
  wire haltreq_q = hartsel_valid && haltreq_vec_q[hartsel_idx];
  wire [NHARTS-1:0] halted_eff_vec = halted_i & ~resume_pending_vec_q
      & {NHARTS{!hart_unavailable_i}};
  wire halted_eff = hartsel_valid && halted_eff_vec[hartsel_idx];
  wire control_write = dmi_req && dmi_wr && dmi_addr == AddrDmcontrol;
  wire [3:0] next_sel = NHARTS == 1 ? '0 : 4'(HartIdxW'(dmi_wdata[19:16]));
  localparam int PcBits = `RAPT_PC_BITS_OF(XLEN);
  localparam bit HypEn64 = rapt_pkg::HypervisorEnable && (XLEN == 64);

  logic [31:0] hart_dcsr[NHARTS];
  logic [XLEN-1:1] hart_dpc[NHARTS];
  logic [XLEN-1:0] dscratch0[NHARTS], dscratch1[NHARTS];
  wire [31:0] dcsr_q = hart_dcsr[hartsel_idx];
  wire [XLEN-1:1] dpc_q = hart_dpc[hartsel_idx];

  logic [31:0] data_q[DataCount];
  logic [31:0] command_q;
  logic [DataCount-1:0] autoexec_q;
  logic auto_pending_q;
  logic [2:0] cmderr_q;
  logic mem_owner_q, mem_cancel_q, bus_bad_beat_q, deactivate_q, sb_cancel_q;
  logic sb_busy, sb_complete, sb_success;
  logic [XLEN-1:0] bus_read_data;
  wire abstract_busy = mem_owner_q || auto_pending_q;
  wire data_access = dmi_req && dmi_addr >= AddrData0 && dmi_addr < AddrData0 + 7'(DataCount);
  wire [$clog2(DataCount)-1:0] data_idx = $clog2(DataCount)'(dmi_addr);
  wire command_write = dmi_req && dmi_wr && dmi_addr == AddrCommand;
  wire cmd_issue = dmactive_q && cmderr_q == 0 && !mem_owner_q
      && !(control_write && (!dmi_wdata[0] || dmi_wdata[1]))
      && (auto_pending_q || command_write);
  wire [31:0] cmd = auto_pending_q ? command_q : dmi_wdata;
  wire [2:0] cmd_size = cmd[22:20];
  wire cmd_transfer = cmd[17];
  wire cmd_write = cmd[16];
  wire [15:0] cmd_regno = cmd[15:0];
  wire cmd_is_gpr = cmd_regno[15:5] == 11'h080;
  wire cmd_is_fpr = cmd_regno[15:5] == 11'h081;
  wire cmd_is_dcsr = cmd_regno == 16'h7b0;
  wire cmd_is_dpc = cmd_regno == 16'h7b1;
  wire cmd_is_dscr0 = cmd_regno == 16'h7b2;
  wire cmd_is_dscr1 = cmd_regno == 16'h7b3;
  wire cmd_is_debug = cmd_regno[15:2] == 14'h1ec;
  wire cmd_is_misa = cmd_regno == 16'h301;
  wire cmd_is_vlenb = rapt_pkg::VectorEnable && cmd_regno == 16'hc22;
  wire cmd_is_csr = cmd_regno[15:12] == 0 && !cmd_is_debug && !cmd_is_misa;
  wire reg_size_ok = cmd_size == 2 || (cmd_size == 3 && (XLEN == 64 || cmd_is_fpr));
  wire reg_supported = cmd_is_gpr || cmd_is_debug || cmd_is_misa || cmd_is_vlenb
      || (cmd_is_fpr && rapt_pkg::FpuEnable)
      || (cmd_is_csr && debug.csr_supported && rapt_pkg::csr_addr_valid(cmd_regno[11:0], XLEN));
  wire reg_command = cmd_issue && cmd[31:24] == 0 && halted_eff;
  wire readonly_write = cmd_transfer && cmd_write && cmd_is_csr && cmd_regno[11:10] == 3;
  wire cmd_accept = reg_command && !cmd[23] && !cmd[18]
      && !readonly_write && (!cmd_transfer || (reg_size_ok && reg_supported));
  wire [63:0] arg0 = {data_q[1], data_q[0]};
  wire [XLEN-1:0] abstract_wdata = cmd_size == 3 ? XLEN'(arg0) : XLEN'(data_q[0]);
  wire [PcBits-1:0] dpc_write_pc = `RAPT_PC_LEGALIZE(XLEN, PcBits, abstract_wdata);
  wire [XLEN-1:0] dpc_write_value = `RAPT_PC_SEXT(XLEN, dpc_write_pc);
  logic [63:0] reg_rdata;
  always_comb begin
    if (cmd_is_gpr) reg_rdata = 64'(dbg_gpr_rdata_i);
    else if (cmd_is_fpr) reg_rdata = debug.fpr_rdata;
    else if (cmd_is_dcsr) reg_rdata = 64'(dcsr_q);
    else if (cmd_is_dpc) reg_rdata = 64'({dpc_q, 1'b0});
    else if (cmd_is_dscr0) reg_rdata = 64'(dscratch0[hartsel_idx]);
    else if (cmd_is_dscr1) reg_rdata = 64'(dscratch1[hartsel_idx]);
    else if (cmd_is_misa) reg_rdata = 64'(rapt_pkg::Misa);
    else if (cmd_is_vlenb) reg_rdata = 64'(rapt_pkg::VectorLength / 8);
    else reg_rdata = 64'(debug.csr_rdata);
  end
  assign debug.reg_addr = cmd_regno[11:0];
  assign debug.reg_wdata = cmd_size == 3 ? arg0 : { {32{cmd_is_fpr}}, data_q[0]};
  assign debug.csr_sel = reg_command && cmd_transfer && cmd_is_csr;
  assign debug.csr_we = cmd_accept && debug.csr_sel && cmd_write;
  assign debug.fpr_sel = reg_command && cmd_is_fpr && cmd_transfer && rapt_pkg::FpuEnable;
  assign debug.fpr_we = cmd_accept && debug.fpr_sel && cmd_write;

  wire [XLEN-1:0] mem_addr;
  if (XLEN == 64) begin : g_mem_addr64
    assign mem_addr = {data_q[3], data_q[2]};
  end else begin : g_mem_addr32
    assign mem_addr = data_q[1];
  end
  wire deactivate = !dmactive_q || (control_write && !dmi_wdata[0]);
  wire reset_start = control_write && dmi_wdata[1] && !ndmreset_q;
  wire mem_command = cmd_issue && cmd[31:24] == 2 && halted_eff;
  wire mem_supported = !cmd[23] && cmd[18:17] == 0 && cmd[15:0] == 0
      && cmd_size <= 3'($clog2(XLEN/8));
  wire mem_addr_ok = (mem_addr & ((XLEN'(1) << cmd_size) - 1)) == 0
      && (mem_addr >> PAddrBits) == 0;
  wire mem_start = mem_command && mem_supported && mem_addr_ok && !sb_busy;
  wire mem_cancel = deactivate || !halted_eff || ndmreset_q || (control_write && dmi_wdata[1]);
  wire mem_return = mem_owner_q && sb_complete && !mem_cancel && !mem_cancel_q;
  wire [XLEN-1:0] next_mem_addr = mem_addr + (XLEN'(1) << command_q[22:20]);

  always_ff @(posedge clock) begin
    if (reset) dmactive_q <= 1'b0;
    else if (control_write) dmactive_q <= dmi_wdata[0];
    if (reset || !dmactive_q) begin
      ndmreset_q <= 1'b0;
      if (reset || !debug.mem_valid) hartsel_q <= '0;
    end else if (control_write) begin
      ndmreset_q <= dmi_wdata[1];
      if (!abstract_busy) hartsel_q <= next_sel;
    end
  end

  for (genvar h = 0; h < NHARTS; h++) begin : g_hart_state
    wire selected = hartsel_eff == h;
    wire target_control = control_write && next_sel == h && !abstract_busy;
    wire reg_write = selected && cmd_accept && cmd_transfer && cmd_write;
    wire entering = halted_i[h] && !halted_prev_vec_q[h] && !hart_unavailable_i;
    logic step_q;
    always_ff @(posedge clock) begin
      if (reset || hart_reset_i) havereset_vec_q[h] <= 1'b1;
      else if (dmactive_q && target_control && dmi_wdata[28]) havereset_vec_q[h] <= 1'b0;
      if (reset || !dmactive_q) begin
        haltreq_vec_q[h] <= 1'b0;
        resethaltreq_vec_q[h] <= 1'b0;
        resumereq_vec_q[h] <= 1'b0;
      end else if (target_control) begin
        haltreq_vec_q[h] <= dmi_wdata[31];
        resumereq_vec_q[h] <= dmi_wdata[30];
        if (dmi_wdata[2]) resethaltreq_vec_q[h] <= 1'b0;
        if (dmi_wdata[3]) resethaltreq_vec_q[h] <= 1'b1;
      end
      if (reset || !dmactive_q || hart_reset_i) begin
        reset_halt_vec_q[h] <= !reset && dmactive_q && resethaltreq_vec_q[h];
        dm_halt_vec_q[h] <= 1'b0;
        halted_prev_vec_q[h] <= 1'b0;
        resumeack_vec_q[h] <= 1'b0;
        resume_pending_vec_q[h] <= 1'b0;
        step_q <= 1'b0;
      end else begin
        halted_prev_vec_q[h] <= halted_i[h] && !hart_unavailable_i;
        if (target_control && (dmi_wdata[30] || dmi_wdata[31])) resumeack_vec_q[h] <= 1'b0;
        if (target_control && dmi_wdata[31]) step_q <= 1'b0;
        if (target_control && dmi_wdata[30] && !dmi_wdata[31] && halted_eff_vec[h])
          resume_pending_vec_q[h] <= 1'b1;
        if (entering) begin
          dm_halt_vec_q[h] <= 1'b1;
          reset_halt_vec_q[h] <= 1'b0;
          step_q <= 1'b0;
        end
        if (resume_pending_vec_q[h] && debug.resume_ack[h]) begin
          resumeack_vec_q[h] <= 1'b1;
          resume_pending_vec_q[h] <= 1'b0;
          dm_halt_vec_q[h] <= 1'b0;
          reset_halt_vec_q[h] <= 1'b0;
          step_q <= hart_dcsr[h][2];
        end
      end
      if (reset) begin
        hart_dcsr[h] <= 32'h4000_0003;
        hart_dpc[h] <= '0;
        dscratch0[h] <= '0;
        dscratch1[h] <= '0;
      end else begin
        if (reg_write && cmd_is_dcsr) begin
          hart_dcsr[h][15:9] <= data_q[0][15:9] & 7'b1011111;
          hart_dcsr[h][5] <= HypEn64 && data_q[0][5];
          hart_dcsr[h][2] <= data_q[0][2];
          hart_dcsr[h][1:0] <= data_q[0][1:0] == 2'd2 ? 2'd3 : data_q[0][1:0];
        end
        if (reg_write && cmd_is_dpc) hart_dpc[h] <= dpc_write_value[XLEN-1:1];
        else if (dmactive_q && entering) hart_dpc[h] <= halt_pc_i[h][XLEN-1:1];
        if (dmactive_q && entering) begin
          hart_dcsr[h][8:6] <= reset_halt_vec_q[h] && !haltreq_vec_q[h]
              ? 3'd5 : debug.cause[h*3+:3];
          hart_dcsr[h][5] <= HypEn64 && debug.virt[h];
          hart_dcsr[h][1:0] <= debug.prv[h*2+:2];
        end
        if (reg_write && cmd_is_dscr0) dscratch0[h] <= abstract_wdata;
        if (reg_write && cmd_is_dscr1) dscratch1[h] <= abstract_wdata;
      end
    end
    assign debug.step[h] = dmactive_q && step_q;
    assign debug.stepie[h] = hart_dcsr[h][11];
    assign debug.stopcount[h] = dmactive_q && halted_i[h] && hart_dcsr[h][10];
    assign debug.stoptime[h] = dmactive_q && halted_i[h] && hart_dcsr[h][9];
    assign debug.ebreak[h*3+:3] = dmactive_q ? {hart_dcsr[h][15], hart_dcsr[h][13:12]} : '0;
    assign debug.resume_valid[h] = dmactive_q && !hart_unavailable_i && resume_pending_vec_q[h];
    assign debug.resume_pc[h*PcBits+:PcBits] = PcBits'({hart_dpc[h], 1'b0});
    assign debug.resume_prv[h*2+:2] = hart_dcsr[h][1:0];
    assign debug.resume_virt[h] = hart_dcsr[h][5];
    `RAPT_SVA_NEXT(clock, reset || !dmactive_q || hart_unavailable_i, DM_RESUME_STABLE,
                   debug.resume_valid[h] && !debug.resume_ack[h], debug.resume_valid[h] && $stable(
                   debug.resume_pc[h*PcBits+:PcBits]))
  end

  always_ff @(posedge clock) begin
    if (reset || !dmactive_q) begin
      command_q <= '0;
      autoexec_q <= '0;
      auto_pending_q <= 1'b0;
      cmderr_q <= '0;
    end else begin
      auto_pending_q <= data_access && autoexec_q[data_idx] && !abstract_busy && cmderr_q == 0;
      if (command_write && !abstract_busy && cmderr_q == 0) command_q <= dmi_wdata;
      if (dmi_req && dmi_wr && dmi_addr == AddrAbstractauto && !abstract_busy)
        autoexec_q <= DataCount'(dmi_wdata);
      if (cmd_accept && cmd_transfer && cmd[19]) command_q[15:0] <= cmd_regno + 1'b1;
      if (cmderr_q == 0 && abstract_busy && (command_write || data_access
          || (dmi_req && dmi_wr && dmi_addr inside {AddrAbstractauto, AddrAbstractcs})))
        cmderr_q <= 3'd1;
      else if (cmd_issue && !halted_eff) cmderr_q <= 3'd4;
      else if (reg_command && readonly_write && reg_supported) cmderr_q <= 3'd3;
      else if (cmd_issue && !cmd_accept && !(mem_command && mem_supported)) cmderr_q <= 3'd2;
      else if (mem_command && !mem_addr_ok) cmderr_q <= 3'd5;
      else if (mem_command && sb_busy) cmderr_q <= 3'd1;
      else if (mem_owner_q && mem_cancel && !deactivate_q && cmderr_q == 0) cmderr_q <= 3'd4;
      else if (mem_return && !sb_success && cmderr_q == 0) cmderr_q <= 3'd5;
      else if (dmi_req && dmi_wr && dmi_addr == AddrAbstractcs && !abstract_busy)
        cmderr_q <= cmderr_q & ~dmi_wdata[10:8];
    end
  end

  for (genvar d = 0; d < DataCount; d++) begin : g_arg
    localparam int Words = XLEN / 32;
    always_ff @(posedge clock) begin
      if (reset || (!dmactive_q && !mem_owner_q) || (deactivate_q && sb_complete)) data_q[d] <= '0;
      else if (data_access && dmi_wr && !abstract_busy && dmactive_q && data_idx == d)
        data_q[d] <= dmi_wdata;
      else if (d < 2 && cmd_accept && cmd_transfer && !cmd_write && (d == 0 || cmd_size == 3))
        data_q[d] <= 32'(reg_rdata >> (32 * d));
      else if (mem_return && sb_success) begin
        if (d < Words && !command_q[16]) data_q[d] <= 32'(bus_read_data >> (32 * d));
        if (d >= Words && command_q[19]) data_q[d] <= 32'(next_mem_addr >> (32 * (d % Words)));
      end
    end
  end

  // SBA owns its payload until the final response, including across dmactive=0.
  // Never withdraw an AXI VALID or discard half of an accepted AW/W pair.
  localparam int ByteOffBits = $clog2(XLEN / 8);
  typedef enum logic [1:0] {
    SbIdle,
    SbReadAddr,
    SbReadData,
    SbWrite
  } sb_state_t;
  sb_state_t sb_state_q;
  logic [PAddrBits-1:0] sbaddress_q, sb_start_addr;
  logic [XLEN-1:0] sbdata_q;
  logic [2:0] sbaccess_q, sberror_q;
  logic sbreadonaddr_q, sbreadondata_q, sbautoincrement_q, sbbusyerror_q;
  logic sb_aw_pending_q, sb_w_pending_q;
  logic sb_address_write, sb_data_access, sb_start, sb_start_write;
  logic sb_enabled;
  logic [31:0] sbcs_rd;
  logic [XLEN/8-1:0] sb_byte_mask;
  logic [XLEN-1:0] sb_read_value;

  assign sb_busy = sb_state_q != SbIdle;
  assign sb_enabled = dmactive_q && !sbbusyerror_q && sberror_q == 0;
  assign sb_address_write = dmi_req && dmi_wr
      && (dmi_addr == AddrSbaddress0 || (PAddrBits > 32 && dmi_addr == AddrSbaddress1));
  assign sb_data_access = dmi_req
      && (dmi_addr == AddrSbdata0 || (XLEN == 64 && dmi_addr == AddrSbdata1));
  assign sb_start_write = dmi_req && dmi_wr && dmi_addr == AddrSbdata0;
  assign sb_start = sb_start_write
      || (dmi_req && dmi_wr && dmi_addr == AddrSbaddress0 && sbreadonaddr_q)
      || (dmi_req && !dmi_wr && dmi_addr == AddrSbdata0 && sbreadondata_q);
  assign sb_start_addr = dmi_wr && dmi_addr == AddrSbaddress0
      ? (sbaddress_q & ~(PAddrBits'(32'hffff_ffff))) | PAddrBits'(dmi_wdata)
      : sbaddress_q;

  always_comb begin
    sbcs_rd = '0;
    sbcs_rd[31:29] = 3'd1;
    sbcs_rd[22] = sbbusyerror_q;
    sbcs_rd[21] = sb_busy;
    sbcs_rd[20] = sbreadonaddr_q;
    sbcs_rd[19:17] = sbaccess_q;
    sbcs_rd[16] = sbautoincrement_q;
    sbcs_rd[15] = sbreadondata_q;
    sbcs_rd[14:12] = sberror_q;
    sbcs_rd[11:5] = 7'(PAddrBits);
    sbcs_rd[3:0] = {XLEN == 64, 3'b111};
  end

  // Abstract arguments stay locked until the final response, even on DM deactivation.
  logic [2:0] mem_size_q;
  // A cacheable abstract access borrows the selected halted hart's L1D until
  // its precise completion. Device accesses and SBA use the external AXI port.
  wire cached_start = HartMemory && rapt_pkg::addr_cacheable(mem_addr);
  logic hart_mem_q;
  assign debug.mem_valid = HartMemory && hart_mem_q;
  assign debug.mem_write = sb_state_q == SbWrite;
  assign debug.mem_size = mem_size_q[1:0];
  assign debug.mem_addr = mem_addr;
  assign debug.mem_wdata = XLEN'(arg0);
  wire [2:0] bus_size = mem_owner_q ? mem_size_q : sbaccess_q;
  wire [XLEN-1:0] bus_addr = mem_owner_q ? mem_addr : XLEN'(sbaddress_q);
  wire [XLEN-1:0] bus_wdata = mem_owner_q ? XLEN'(arg0) : sbdata_q;
  wire [ByteOffBits-1:0] lane = bus_addr[ByteOffBits-1:0];
  always_ff @(posedge clock) begin
    if (reset || sb_complete) begin
      mem_owner_q <= 1'b0;
      hart_mem_q <= 1'b0;
      mem_cancel_q <= 1'b0;
      bus_bad_beat_q <= 1'b0;
      deactivate_q <= 1'b0;
      sb_cancel_q <= 1'b0;
    end else begin
      if (sb_busy && deactivate) deactivate_q <= 1'b1;
      if (sb_busy && reset_start) sb_cancel_q <= 1'b1;
      if (mem_start) begin
        mem_owner_q <= 1'b1;
        hart_mem_q <= cached_start;
      end
      if (mem_owner_q && (mem_cancel || !dmactive_q)) mem_cancel_q <= 1'b1;
      if (sb_axi_rvalid && sb_axi_rready && !sb_axi_rlast) bus_bad_beat_q <= 1'b1;
    end
    if (mem_start) mem_size_q <= cmd_size;
  end
  assign sb_axi_araddr = bus_addr;
  assign sb_axi_arid = 4'hf;
  assign sb_axi_arlen = '0;
  assign sb_axi_arsize = bus_size;
  assign sb_axi_arburst = 2'b01;
  assign sb_axi_arcache = '0;
  assign sb_axi_arvalid = sb_state_q == SbReadAddr;
  assign sb_axi_rready = sb_state_q == SbReadData && !debug.mem_valid;
  assign sb_axi_awaddr = bus_addr;
  assign sb_axi_awid = 4'hf;
  assign sb_axi_awlen = '0;
  assign sb_axi_awsize = bus_size;
  assign sb_axi_awburst = 2'b01;
  assign sb_axi_awcache = '0;
  assign sb_axi_awvalid = sb_state_q == SbWrite && sb_aw_pending_q;
  assign sb_byte_mask = (XLEN / 8)'('1) >> ((XLEN / 8) - (1 << bus_size));
  assign sb_axi_wdata = bus_wdata << (lane * 8);
  assign sb_axi_wstrb = sb_byte_mask << lane;
  assign sb_axi_wlast = 1'b1;
  assign sb_axi_wvalid = sb_state_q == SbWrite && sb_w_pending_q;
  wire write_pending = sb_aw_pending_q || sb_w_pending_q;
  assign sb_axi_bready = sb_state_q == SbWrite && !debug.mem_valid && !write_pending;
  assign sb_read_value = (debug.mem_valid ? debug.mem_rdata : sb_axi_rdata) >> (lane * 8);
  assign sb_complete = (sb_axi_rready && sb_axi_rvalid && sb_axi_rlast)
      || (sb_axi_bready && sb_axi_bvalid) || (debug.mem_valid && debug.mem_ready);
  always_comb begin
    case (bus_size)
      0: bus_read_data = XLEN'(sb_read_value[7:0]);
      1: bus_read_data = XLEN'(sb_read_value[15:0]);
      2: bus_read_data = XLEN'(sb_read_value[31:0]);
      default: bus_read_data = sb_read_value;
    endcase
  end
  wire [1:0] bus_resp = sb_state_q == SbReadData ? sb_axi_rresp : sb_axi_bresp;
  assign sb_success = (debug.mem_valid ? !debug.mem_error : bus_resp == 0)
      && !sb_cancel_q && !reset_start && !bus_bad_beat_q
      && (mem_owner_q || sberror_q == 0);

  always_ff @(posedge clock) begin
    if (reset || (!dmactive_q && !sb_busy) || (sb_complete && (deactivate_q || deactivate))) begin
      sb_state_q <= SbIdle;
      sbaddress_q <= '0;
      sbdata_q <= '0;
      sbaccess_q <= 3'd2;
      sbreadonaddr_q <= 1'b0;
      sbreadondata_q <= 1'b0;
      sbautoincrement_q <= 1'b0;
      sbbusyerror_q <= 1'b0;
      sberror_q <= '0;
      sb_aw_pending_q <= 1'b0;
      sb_w_pending_q <= 1'b0;
    end else begin
      if (sb_axi_arvalid && sb_axi_arready) sb_state_q <= SbReadData;
      if (sb_axi_awvalid && sb_axi_awready) sb_aw_pending_q <= 1'b0;
      if (sb_axi_wvalid && sb_axi_wready) sb_w_pending_q <= 1'b0;
      // A malformed multi-beat response is drained, then reported as other.
      if (!mem_owner_q && sb_axi_rvalid && sb_axi_rready && !sb_axi_rlast) sberror_q <= 3'd7;
      if (sb_complete) begin
        sb_state_q <= SbIdle;
        if (!mem_owner_q && !sb_success) begin
          if (sberror_q == 0) sberror_q <= bus_resp == 2'b11 ? 3'd2 : 3'd7;
        end else if (!mem_owner_q) begin
          if (sb_state_q == SbReadData) begin
            sbdata_q <= bus_read_data;
          end
          if (sbautoincrement_q) sbaddress_q <= sbaddress_q + (PAddrBits'(1) << sbaccess_q);
        end
      end
      if (mem_start) begin
        if (cmd_write) begin
          sb_state_q <= SbWrite;
          sb_aw_pending_q <= !cached_start;
          sb_w_pending_q <= !cached_start;
        end else sb_state_q <= cached_start ? SbReadData : SbReadAddr;
      end
      if (dmactive_q) begin
        if (dmi_req && dmi_wr && dmi_addr == AddrSbcs && !sb_busy) begin
          sbbusyerror_q <= sbbusyerror_q && !dmi_wdata[22];
          sberror_q <= sberror_q & ~dmi_wdata[14:12];
          sbreadonaddr_q <= dmi_wdata[20];
          sbaccess_q <= dmi_wdata[19:17];
          sbautoincrement_q <= dmi_wdata[16];
          sbreadondata_q <= dmi_wdata[15];
        end
        if ((sb_busy || mem_start) && (sb_address_write || sb_data_access)) sbbusyerror_q <= 1'b1;
        if (!sb_busy && !mem_start && sb_address_write) begin
          if (dmi_addr == AddrSbaddress0) sbaddress_q <= sb_start_addr;
          else
            sbaddress_q <= (sbaddress_q & PAddrBits'(32'hffff_ffff))
              | (PAddrBits'(dmi_wdata) << 32);
        end
        if (!sb_busy && !mem_start && sb_enabled) begin
          if (sb_data_access && dmi_wr) begin
            if (dmi_addr == AddrSbdata0)
              sbdata_q <= (sbdata_q & ~(XLEN'(32'hffff_ffff))) | XLEN'(dmi_wdata);
            else sbdata_q <= (sbdata_q & XLEN'(32'hffff_ffff)) | (XLEN'(dmi_wdata) << 32);
          end
          if (sb_start) begin
            if (sbaccess_q > 3'(ByteOffBits)) sberror_q <= 3'd4;
            else if ((sb_start_addr & ((PAddrBits'(1) << sbaccess_q) - 1)) != 0) sberror_q <= 3'd3;
            else if (sb_start_write) begin
              sb_state_q <= SbWrite;
              sb_aw_pending_q <= 1'b1;
              sb_w_pending_q <= 1'b1;
            end else sb_state_q <= SbReadAddr;
          end
        end
      end
    end
  end

`ifdef RAPT_SVA_ACTIVE
  logic [XLEN+2:0] sb_ar_payload, sb_aw_payload;
  logic [XLEN+XLEN/8-1:0] sb_w_payload;
  assign sb_ar_payload = {sb_axi_araddr, sb_axi_arsize};
  assign sb_aw_payload = {sb_axi_awaddr, sb_axi_awsize};
  assign sb_w_payload  = {sb_axi_wdata, sb_axi_wstrb};
  `RAPT_SVA_NEXT(clock, reset, DM_SBA_AR_STABLE, sb_axi_arvalid && !sb_axi_arready,
                 sb_axi_arvalid && $stable(sb_ar_payload))
  `RAPT_SVA_NEXT(clock, reset, DM_SBA_AW_STABLE, sb_axi_awvalid && !sb_axi_awready,
                 sb_axi_awvalid && $stable(sb_aw_payload))
  `RAPT_SVA_NEXT(clock, reset, DM_SBA_W_STABLE, sb_axi_wvalid && !sb_axi_wready,
                 sb_axi_wvalid && $stable(sb_w_payload))
`endif

  // ----------------------------------------------------------
  // Combinational read mux
  // ----------------------------------------------------------
  logic [31:0] dmstatus_val;
  // Layout (Debug Spec 1.0 dmstatus):
  //   [3:0]   version       = 3 (1.0)
  //   [7]     authenticated = 1
  //   [8]     anyhalted     = halted_i
  //   [9]     allhalted     = halted_i
  //   [10]    anyrunning    = !halted_i
  //   [11]    allrunning    = !halted_i
  //   [16]    anyresumeack  = resumeack_q
  //   [17]    allresumeack  = resumeack_q
  always_comb begin
    dmstatus_val = 32'h0000_00a3;  // version=3, authenticated, hasresethaltreq
    if (!hartsel_valid) begin
      dmstatus_val[15:14] = 2'b11;  // anynonexistent, allnonexistent
    end else begin
      dmstatus_val[9:8]   = {2{halted_eff}};
      dmstatus_val[11:10] = {2{!halted_eff && !hart_unavailable_i}};
      dmstatus_val[13:12] = {2{hart_unavailable_i}};
      dmstatus_val[17:16] = {2{resumeack_q && !hart_unavailable_i}};
      dmstatus_val[19:18] = {2{havereset_q}};
    end
    dmstatus_val[24] = ndmreset_q || hart_unavailable_i;
  end

  logic [31:0] dmcontrol_rd;
  // haltreq is WARZ and resumereq is W1 (Debug Spec 1.0 Sec.3.14.2): both read
  // as zero, so a debugger read-modify-write cannot re-assert a stale request.
  assign dmcontrol_rd = {
    1'b0,  // [31] haltreq: WARZ
    1'b0,  // [30] resumereq: W1
    4'b0,  // [29:26] hartreset, ackhavereset, hasel = 0
    6'b0,  // [25:20] hartsello[9:4] = 0
    hartsel_eff,  // [19:16] hartsello[3:0]
    14'b0,  // [15:2] hartselhi, resethaltreq = 0
    ndmreset_q,  // [1]
    dmactive_q  // [0]
  };

  logic [31:0] haltsum0_rd;
  assign haltsum0_rd = {{(32 - NHARTS) {1'b0}}, halted_eff_vec};

  logic [31:0] abstractcs_rd;
  // Physical abstract accesses use the debug bus master's PMP-independent view.
  assign abstractcs_rd = (32'(abstract_busy) << 12) | 32'h800 | (32'(cmderr_q) << 8)
      | 32'(DataCount);

  always_comb begin
    dmi_rdata = '0;
    unique case (dmi_addr)
      AddrData0, AddrData1, AddrData2, AddrData3:
        if (dmi_addr < AddrData0 + 7'(DataCount)) dmi_rdata = data_q[data_idx];
      AddrAbstractauto: dmi_rdata = 32'(autoexec_q);
      AddrDmcontrol:  dmi_rdata = dmcontrol_rd;
      AddrDmstatus:   dmi_rdata = dmstatus_val;
      AddrHartinfo:   dmi_rdata = '0;
      AddrAbstractcs: dmi_rdata = abstractcs_rd;
      AddrCommand:    dmi_rdata = '0;  // RAZ
      AddrSbcs:       dmi_rdata = sbcs_rd;
      AddrSbaddress0: dmi_rdata = 32'(sbaddress_q);
      AddrSbaddress1: dmi_rdata = 32'(sbaddress_q >> 32);
      AddrSbdata0:    dmi_rdata = sbdata_q[31:0];
      AddrSbdata1:    dmi_rdata = XLEN == 64 ? 32'(sbdata_q >> 32) : '0;
      AddrHaltsum0:   dmi_rdata = haltsum0_rd;
      default:        dmi_rdata = '0;
    endcase
  end

  assign dmi_resp = 2'b00;  // always OK
  // A pending step never suppresses an explicit halt request. Release halt
  // only after the resume redirect has been acknowledged by the hart.
  for (genvar h = 0; h < NHARTS; h++) begin : g_hart_req_out
    assign haltreq_o[h] = ((haltreq_vec_q[h] | dm_halt_vec_q[h]
        | reset_halt_vec_q[h] | resume_pending_vec_q[h]) & dmactive_q)
        || (debug.mem_valid && int'(hartsel_eff) == h);
    assign resumereq_o[h] = resumereq_vec_q[h] & dmactive_q;
  end
  assign ndmreset_o = ndmreset_q & dmactive_q;
  assign debug.enable = dmactive_q;
  assign debug.hartsel = hartsel_eff;

  `RAPT_SVA_IMPLY(clock, reset, DM_GPR_WRITE_HALTED, dbg_gpr_we_o, halted_eff)

  // Drive the debug-GPR write port for one cycle when an accepted abstract
  // command issues a transfer-write to a GPR target. rapt_prf samples this
  // on the same rising edge that latches the new dcsr_q / dpc_q above, so
  // the architectural and DM views stay in sync.
  assign dbg_gpr_we_o = cmd_accept && cmd_transfer && cmd_write && cmd_is_gpr;
  assign dbg_gpr_addr_o = cmd_regno[4:0];
  assign dbg_gpr_wdata_o = abstract_wdata;

endmodule
