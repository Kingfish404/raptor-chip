// Unified Raptor FPGA SoC integrating:
//   - Raptor cluster (`rapt`, including CLINT, PLIC, DesignWare APB WDT +
//     Sticky Flight Recorder, JTAG Debug Module, and optional Coherent DMA hub)
//   - Unified SoC interconnect (`rapt_soc_bus`: DDR4/BRAM, ROM, SRAM, UART, RTC)
//   - Optional 2D blitter and RAM-backed VirtIO block device
//   - Optional OASIS VirtIO 1.2 virtio-mmio NIC (`rapt_virtio_mmio_net`)
//   - Optional FPGA-to-QEMU RQIO I/O & DMA bridge (`rapt_qemu_io_bridge`)
//   - Optional JTAG replay / hardware sampling bridge (`RAPT_SAMPLING`)
module rapt_fpga_soc #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit WithDdr = 0,
    parameter bit WithPeripheral = 0,
    parameter bit WithRtc = 1,
    parameter bit WithLocalVirtioNet = 0,
    parameter bit WithQemuBridge = 0,
    parameter bit With2dBlitter = 0,
    parameter bit WithLocalVirtioBlk = 0,
    parameter logic [63:0] VblkBackingBase = 64'h9000_0000,
    parameter logic [63:0] VblkCapacitySectors = 64'd32768,
    parameter bit VblkReadOnly = 1'b0,
    localparam bit WithIo = WithLocalVirtioNet || WithQemuBridge || With2dBlitter
        || WithLocalVirtioBlk,
    parameter bit CoherentDma = WithIo,
    parameter bit RqioUdpMode = 1'b0,
    parameter bit FilterUnicast = 1'b0,
    parameter logic [47:0] LocalMac = 48'h0105_5041_5202,
    parameter logic [47:0] BridgeMac = 48'h0215_5041_5202,
    parameter logic [31:0] BridgeIp = 32'hc0a8_325d,
    parameter logic [31:0] HostIp = 32'hc0a8_3201,
    parameter logic [15:0] RqioUdpPort = 16'd9885,
    parameter int RamBytes = 131072,
    parameter int ClockHz = 50_000_000,
    parameter int ResetQuiesceCycles = ClockHz,
    parameter int WdtTickDiv = (ClockHz >= 1_000_000) ? (ClockHz / 1_000_000) : 1,
    parameter string RomFile = "boot.hex",
    parameter bit WithJtagDebug = 0,
    parameter bit SocL1dWriteBack = 1'b1
) (
    input logic clk,
    input logic reset,
    input logic cold_reset_i,
    input logic uart_rx,
    output logic uart_tx,
    output logic writeback_error,
    output logic wdt_reset_req_o,
    output logic warm_reset_req_o,
    output logic sw_poweroff_o,
    // Optional board peripheral window (0x1800_0000)
    output logic peripheral_rd,
    output logic peripheral_wr,
    output logic [15:0] peripheral_raddr,
    output logic [15:0] peripheral_waddr,
    output logic [31:0] peripheral_wdata,
    output logic [3:0] peripheral_wstrb,
    input logic [31:0] peripheral_rdata,
    input logic peripheral_irq,
    // Ethernet packet stream (active when WithLocalVirtioNet || WithQemuBridge)
    input logic eth_link_up_i,
    input logic [7:0] eth_rx_data_i,
    input logic eth_rx_valid_i,
    input logic eth_rx_last_i,
    output logic eth_rx_ready_o,
    output logic [7:0] eth_tx_data_o,
    output logic eth_tx_valid_o,
    output logic eth_tx_last_o,
    input logic eth_tx_ready_i,
    // Optional SLIP + CRC16 fallback byte-stream tunnel (UART / JTAG)
    input logic bridge_use_slip_i,
    input logic [7:0] slip_rx_data_i,
    input logic slip_rx_valid_i,
    output logic slip_rx_ready_o,
    output logic [7:0] slip_tx_data_o,
    output logic slip_tx_valid_o,
    input logic slip_tx_ready_i,
`ifdef RAPT_SAMPLING
    axi4_if.slave replay,
`endif
`ifdef FPGA_WITH_JTAG_PINS
    input logic jtag_tck,
    input logic jtag_tms,
    input logic jtag_tdi,
    output logic jtag_tdo,
`endif
    axi4_if.master ddr
);
  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) cpu ();
  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) legacy_dma ();
  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) dma_vblk ();
  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) dma_blitter ();

  localparam int RstCntW = (ResetQuiesceCycles > 256) ? $clog2(ResetQuiesceCycles + 1) : 9;
  localparam logic [3:0] CauseCold = 4'd0;
  localparam logic [3:0] CauseSwWarm = 4'd1;
  localparam logic [3:0] CauseSwHardFallback = 4'd2;
  localparam logic [3:0] CauseWdtWarm = 4'd3;
  localparam logic [3:0] CauseWdtHardFallback = 4'd4;

  logic uart_irq, rtc_irq, vnet_irq, blitter_irq, vblk_irq, bus_idle, core_reset;
  logic unused_core_reset;
  logic core_wdt_reset_req, bus_sw_reset_req;
  typedef enum logic [1:0] {
    SwRstIdle,
    SwRstQuiesce,
    SwRstWarmPulse,
    SwRstHardPulse
  } sw_rst_state_t;
  sw_rst_state_t sw_rst_q;
  logic [RstCntW-1:0] sw_rst_cnt_q;
  logic rst_from_wdt_q, wdt_req_prev_q;
  logic [3:0] last_reset_cause_q;
  logic [7:0] wdt_warm_cnt_q, hard_fallback_cnt_q;
  wire bus_quiesce_req = (sw_rst_q != SwRstIdle);
  wire [31:0] reset_cause_word = {
    8'd0, hard_fallback_cnt_q, wdt_warm_cnt_q, 4'd0, last_reset_cause_q
  };
  logic [31:0] bridge_irq_mask;
  wire unused_irq_zero = bridge_irq_mask[0];
  logic [31:1] core_irq;
  logic ext_wr_valid, ext_wr_pending;
  logic [XLEN-1:0] ext_wr_first, ext_wr_last;

  logic vnet_req_valid, vnet_req_write, vnet_resp_valid, vnet_resp_err;
  logic [11:0] vnet_req_addr;
  logic [1:0] vnet_req_size;
  logic [63:0] vnet_req_wdata, vnet_resp_rdata;
  logic [7:0] vnet_req_wstrb;

  logic bridge_req_valid, bridge_req_write, bridge_resp_valid, bridge_resp_err;
  logic [31:0] bridge_req_addr;
  logic [1:0] bridge_req_size;
  logic [63:0] bridge_req_wdata, bridge_resp_rdata;
  logic [7:0] bridge_req_wstrb;

  rapt_pkg::io_dma_req_t dma_req;
  rapt_pkg::io_dma_rsp_t dma_rsp;
  rapt_pkg::io_mmio_req_t mmio_req;
  rapt_pkg::io_mmio_rsp_t mmio_rsp;

`ifdef RAPT_SAMPLING
  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) memory_bus ();
  logic replay_reset;
  rapt_sample_if #(.XLEN(XLEN)) sample ();
  rapt_sample_bridge #(
      .XLEN(XLEN),
      .BuildId(`FPGA_SOURCE_ID)
  ) sampling (
      .clk,
      .reset,
      .bus_idle,
      .writeback_error,
      .cpu_reset(replay_reset),
      .host(replay),
      .cpu,
      .mem(memory_bus),
      .sample
  );
  assign core_reset = reset || replay_reset;
  // Hardware sampling captures use the virt UART's PLIC source 10.
  assign core_irq = {15'b0, vblk_irq, blitter_irq, 4'b0, uart_irq, 9'b0};
`else
  assign core_reset = reset;
  // PLIC interrupt assignment (IRQ 8 is also ORed internally inside `rapt`
  // with the cluster DesignWare APB Watchdog pretimeout IRQ):
  //   IRQ 1: UART
  //   IRQ 2: VirtIO-Net (local RTL DMA NIC or remote QEMU NIC) / board peripheral
  //   IRQ 3: VirtIO-Blk0 (remote QEMU bridge)
  //   IRQ 4: SDHCI (remote QEMU bridge)
  //   IRQ 5: VirtIO-RNG (remote QEMU bridge)
  //   IRQ 6: Goldfish RTC (local RTL RTC or remote QEMU bridge)
  //   IRQ 7: VirtIO-Blk1 (remote QEMU bridge)
  //   IRQ 8: DesignWare APB Watchdog (cluster-internal) / remote QEMU bridge
  //   IRQ 9..31: Remote QEMU devices (PCIe/NVMe INTx=11..14)
  //   IRQ 15: Local 2D blitter
  //   IRQ 16: Local VirtIO block
  assign core_irq[1] = uart_irq | (WithQemuBridge ? bridge_irq_mask[1] : 1'b0);
  assign core_irq[2] = (WithLocalVirtioNet ? vnet_irq : 1'b0)
                     | (WithQemuBridge ? bridge_irq_mask[2] : 1'b0)
                     | (WithPeripheral ? peripheral_irq : 1'b0);
  assign core_irq[5:3] = WithQemuBridge ? bridge_irq_mask[5:3] : 3'b0;
  assign core_irq[6] = rtc_irq | (WithQemuBridge ? bridge_irq_mask[6] : 1'b0);
  assign core_irq[14:7] = bridge_irq_mask[14:7];
  assign core_irq[15] = blitter_irq | bridge_irq_mask[15];
  assign core_irq[16] = vblk_irq | bridge_irq_mask[16];
  assign core_irq[31:17] = bridge_irq_mask[31:17];
`endif

  logic jtag_reset_n, jtag_tick, dtm_tms, dtm_tdi, dtm_tdo;
  rapt_fpga_jtag_mux #(
      .WithJtagDebug(WithJtagDebug)
  ) jtag_mux (
      .clk,
      .reset,
`ifdef FPGA_WITH_JTAG_PINS
      .jtag_tck,
      .jtag_tms,
      .jtag_tdi,
      .jtag_tdo,
`endif
      .trst_n(jtag_reset_n),
      .tck_en(jtag_tick),
      .tms(dtm_tms),
      .tdi(dtm_tdi),
      .tdo(dtm_tdo)
  );

  // The board bus, sampling bridge and DDR peripherals retain XLEN lanes.
  axi4_if #(.XLEN(XLEN)) cluster ();
  rapt_axi4_width_conv bridge_to_board (
      .clock(clk),
      .reset(core_reset),
      .upstream(cluster),
      .downstream(cpu)
  );

  rapt #(
      .XLEN(XLEN),
      .L1dWriteBack(SocL1dWriteBack),
      .WithCoherentDma(CoherentDma),
      .DmaRamBase(rapt_fpga_map_pkg::RamBase),
      .DmaRamBytes(WithDdr ? rapt_fpga_map_pkg::DdrBytes : 64'(RamBytes)),
      .WdtTickDiv(WdtTickDiv)
  ) core (
      .io_dma_i(dma_req),
      .io_dma_o(dma_rsp),
      .io_mmio_o(mmio_req),
      .io_mmio_i(mmio_rsp),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clk),
      .reset(core_reset),
      .cold_reset_i(cold_reset_i),
      .wdt_reset_req_o(core_wdt_reset_req),
`ifdef RAPT_SAMPLING
      .sample,
`endif
      .core_reset_o(unused_core_reset),
      .writeback_error_o(writeback_error),
      .external_write_valid_i(ext_wr_valid),
      .external_write_pending_i(ext_wr_pending),
      .external_write_first_i(ext_wr_first),
      .external_write_last_i(ext_wr_last),
      .io_interrupt(1'b0),
      .ext_irq_i(core_irq),
      .jtag_trst_n(jtag_reset_n),
      .jtag_tms(dtm_tms),
      .jtag_tdi(dtm_tdi),
      .jtag_tdo(dtm_tdo),
      .jtag_tck_en(jtag_tick),
      .io_master_arcache(cluster.arcache),
      .io_master_arburst(cluster.arburst),
      .io_master_arsize(cluster.arsize),
      .io_master_arlen(cluster.arlen),
      .io_master_arid(cluster.arid),
      .io_master_araddr(cluster.araddr),
      .io_master_arvalid(cluster.arvalid),
      .io_master_arready(cluster.arready),
      .io_master_rid(cluster.rid),
      .io_master_rlast(cluster.rlast),
      .io_master_rdata(cluster.rdata),
      .io_master_rresp(cluster.rresp),
      .io_master_rvalid(cluster.rvalid),
      .io_master_rready(cluster.rready),
      .io_master_awcache(cluster.awcache),
      .io_master_awburst(cluster.awburst),
      .io_master_awsize(cluster.awsize),
      .io_master_awlen(cluster.awlen),
      .io_master_awid(cluster.awid),
      .io_master_awaddr(cluster.awaddr),
      .io_master_awvalid(cluster.awvalid),
      .io_master_awready(cluster.awready),
      .io_master_wlast(cluster.wlast),
      .io_master_wdata(cluster.wdata),
      .io_master_wstrb(cluster.wstrb),
      .io_master_wvalid(cluster.wvalid),
      .io_master_wready(cluster.wready),
      .io_master_bid(cluster.bid),
      .io_master_bresp(cluster.bresp),
      .io_master_bvalid(cluster.bvalid),
      .io_master_bready(cluster.bready)
  );

  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) dma_vnet ();
  axi4_if #(
      .XLEN(XLEN),
      .DataW(XLEN)
  ) dma_bridge ();
  if (WithLocalVirtioNet || WithQemuBridge) begin : g_network
    logic [7:0] rqio_rx_data, rqio_tx_data, vnet_rx_data, vnet_tx_data;
    logic rqio_rx_valid, rqio_rx_last, rqio_rx_ready;
    logic rqio_tx_valid, rqio_tx_last, rqio_tx_ready;
    logic vnet_rx_valid, vnet_rx_last, vnet_rx_ready;
    logic vnet_tx_valid, vnet_tx_last, vnet_tx_ready;

    rapt_eth_rqio_mux #(
        .UdpMode(RqioUdpMode),
        .BridgeMac(BridgeMac),
        .BridgeIp(BridgeIp),
        .RqioUdpPort(RqioUdpPort)
    ) u_eth_mux (
        .clk(clk),
        .reset(reset),
        .mac_rx_data_i(eth_rx_data_i),
        .mac_rx_valid_i(eth_rx_valid_i),
        .mac_rx_last_i(eth_rx_last_i),
        .mac_rx_ready_o(eth_rx_ready_o),
        .mac_tx_data_o(eth_tx_data_o),
        .mac_tx_valid_o(eth_tx_valid_o),
        .mac_tx_last_o(eth_tx_last_o),
        .mac_tx_ready_i(eth_tx_ready_i),
        .rqio_rx_data_o(rqio_rx_data),
        .rqio_rx_valid_o(rqio_rx_valid),
        .rqio_rx_last_o(rqio_rx_last),
        .rqio_rx_ready_i(rqio_rx_ready),
        .rqio_tx_data_i(rqio_tx_data),
        .rqio_tx_valid_i(rqio_tx_valid),
        .rqio_tx_last_i(rqio_tx_last),
        .rqio_tx_ready_o(rqio_tx_ready),
        .vnet_rx_data_o(vnet_rx_data),
        .vnet_rx_valid_o(vnet_rx_valid),
        .vnet_rx_last_o(vnet_rx_last),
        .vnet_rx_ready_i(vnet_rx_ready),
        .vnet_tx_data_i(vnet_tx_data),
        .vnet_tx_valid_i(vnet_tx_valid),
        .vnet_tx_last_i(vnet_tx_last),
        .vnet_tx_ready_o(vnet_tx_ready)
    );

    if (WithLocalVirtioNet) begin : g_virtio_net
      rapt_virtio_mmio_net #(
          .XLEN(XLEN),
          .LocalMac(LocalMac),
          .FilterUnicast(FilterUnicast)
      ) u_vnet (
          .clk(clk),
          .reset(reset),
          .link_up_i(eth_link_up_i),
          .req_valid_i(vnet_req_valid),
          .req_write_i(vnet_req_write),
          .req_addr_i(vnet_req_addr),
          .req_size_i(vnet_req_size),
          .req_wdata_i(vnet_req_wdata),
          .req_wstrb_i(vnet_req_wstrb),
          .resp_valid_o(vnet_resp_valid),
          .resp_rdata_o(vnet_resp_rdata),
          .resp_err_o(vnet_resp_err),
          .irq_o(vnet_irq),
          .dma(dma_vnet),
          .rx_axis_tdata_i(vnet_rx_data),
          .rx_axis_tvalid_i(vnet_rx_valid),
          .rx_axis_tlast_i(vnet_rx_last),
          .rx_axis_tready_o(vnet_rx_ready),
          .tx_axis_tdata_o(vnet_tx_data),
          .tx_axis_tvalid_o(vnet_tx_valid),
          .tx_axis_tlast_o(vnet_tx_last),
          .tx_axis_tready_i(vnet_tx_ready)
      );
    end else begin : g_no_virtio_net
      assign vnet_resp_valid = 1'b1;
      assign vnet_resp_rdata = 64'd0;
      assign vnet_resp_err   = 1'b1;
      assign vnet_irq        = 1'b0;
      assign vnet_rx_ready   = 1'b1;
      assign vnet_tx_data    = 8'h00;
      assign vnet_tx_valid   = 1'b0;
      assign vnet_tx_last    = 1'b0;
      rapt_axi4_dma_idle idle (.dma(dma_vnet));
    end

    if (WithQemuBridge) begin : g_qemu_bridge
      rapt_qemu_io_bridge #(
          .XLEN(XLEN),
          .LocalMac(RqioUdpMode ? BridgeMac : LocalMac),
          .UdpMode(RqioUdpMode),
          .BridgeIp(BridgeIp),
          .HostIp(HostIp),
          .RqioUdpPort(RqioUdpPort)
      ) u_bridge (
          .clk(clk),
          .reset(reset),
          .use_slip_i(bridge_use_slip_i),
          .mmio_valid_i(bridge_req_valid),
          .mmio_write_i(bridge_req_write),
          .mmio_addr_i(bridge_req_addr),
          .mmio_size_i(bridge_req_size),
          .mmio_wdata_i(bridge_req_wdata),
          .mmio_wstrb_i(bridge_req_wstrb),
          .mmio_ready_o(bridge_resp_valid),
          .mmio_rdata_o(bridge_resp_rdata),
          .mmio_err_o(bridge_resp_err),
          .irq_mask_o(bridge_irq_mask),
          .dma(dma_bridge),
          .eth_rx_data_i(rqio_rx_data),
          .eth_rx_valid_i(rqio_rx_valid),
          .eth_rx_last_i(rqio_rx_last),
          .eth_rx_ready_o(rqio_rx_ready),
          .eth_tx_data_o(rqio_tx_data),
          .eth_tx_valid_o(rqio_tx_valid),
          .eth_tx_last_o(rqio_tx_last),
          .eth_tx_ready_i(rqio_tx_ready),
          .slip_rx_data_i(slip_rx_data_i),
          .slip_rx_valid_i(slip_rx_valid_i),
          .slip_rx_ready_o(slip_rx_ready_o),
          .slip_tx_data_o(slip_tx_data_o),
          .slip_tx_valid_o(slip_tx_valid_o),
          .slip_tx_ready_i(slip_tx_ready_i)
      );
    end else begin : g_no_qemu_bridge
      assign bridge_resp_valid  = 1'b1;
      assign bridge_resp_rdata  = 64'd0;
      assign bridge_resp_err    = 1'b1;
      assign bridge_irq_mask    = 32'd0;
      assign rqio_rx_ready      = 1'b1;
      assign rqio_tx_data       = 8'h00;
      assign rqio_tx_valid      = 1'b0;
      assign rqio_tx_last       = 1'b0;
      assign slip_rx_ready_o    = 1'b1;
      assign slip_tx_data_o     = 8'h00;
      assign slip_tx_valid_o    = 1'b0;
      rapt_axi4_dma_idle idle (.dma(dma_bridge));
    end

  end else begin : g_no_network
    wire unused_io_in = &{
      1'b0,
      eth_link_up_i,
      eth_rx_data_i,
      eth_rx_valid_i,
      eth_rx_last_i,
      eth_tx_ready_i,
      bridge_use_slip_i,
      slip_rx_data_i,
      slip_rx_valid_i,
      slip_tx_ready_i
    };
    assign eth_rx_ready_o     = 1'b1;
    assign eth_tx_data_o      = 8'h00;
    assign eth_tx_valid_o     = 1'b0;
    assign eth_tx_last_o      = 1'b0;
    assign slip_rx_ready_o    = 1'b1;
    assign slip_tx_data_o     = 8'h00;
    assign slip_tx_valid_o    = 1'b0;
    assign vnet_resp_valid    = 1'b1;
    assign vnet_resp_rdata    = 64'd0;
    assign vnet_resp_err      = 1'b1;
    assign vnet_irq           = 1'b0;
    assign bridge_resp_valid  = 1'b1;
    assign bridge_resp_rdata  = 64'd0;
    assign bridge_resp_err    = 1'b1;
    assign bridge_irq_mask    = 32'd0;
    rapt_axi4_dma_idle idle_net (.dma(dma_vnet));
    rapt_axi4_dma_idle idle_bridge (.dma(dma_bridge));
  end

  if (!WithLocalVirtioNet) begin : g_unused_vnet
    wire unused_vnet = &{1'b0, vnet_req_valid, vnet_req_write, vnet_req_addr, vnet_req_size,
                         vnet_req_wdata, vnet_req_wstrb};
  end
  if (!WithQemuBridge) begin : g_unused_bridge
    wire unused_bridge = &{1'b0, bridge_req_valid, bridge_req_write, bridge_req_addr,
                           bridge_req_size, bridge_req_wdata, bridge_req_wstrb};
  end

  if (WithIo) begin : g_io
    axi4_if #(
        .XLEN(XLEN),
        .DataW(XLEN)
    ) dma_bus ();
    // Preserve the original network-only path when both extra masters are off.
    if (WithLocalVirtioBlk || With2dBlitter) begin : g_dma_tree
      axi4_if #(
          .XLEN(XLEN),
          .DataW(XLEN)
      ) virtio ();
      axi4_if #(
          .XLEN(XLEN),
          .DataW(XLEN)
      ) graphics ();
      rapt_axi4_dma_arb #(
          .XLEN(XLEN),
          .IdBit(2)
      ) u_virtio (
          .clk,
          .reset,
          .m0(dma_vnet),
          .m1(dma_vblk),
          .out(virtio)
      );
      rapt_axi4_dma_arb #(
          .XLEN(XLEN),
          .IdBit(2)
      ) u_graphics (
          .clk,
          .reset,
          .m0(dma_bridge),
          .m1(dma_blitter),
          .out(graphics)
      );
      rapt_axi4_dma_arb #(
          .XLEN(XLEN),
          .IdBit(3)
      ) u_root (
          .clk,
          .reset,
          .m0(virtio),
          .m1(graphics),
          .out(dma_bus)
      );
    end else begin : g_network_dma
      rapt_axi4_dma_arb #(
          .XLEN(XLEN)
      ) u_dma_arb (
          .clk,
          .reset,
          .m0(dma_vnet),
          .m1(dma_bridge),
          .out(dma_bus)
      );
    end

    assign dma_req.wvalid     = CoherentDma ? dma_bus.wvalid  : 1'b0;
    assign legacy_dma.wvalid  = CoherentDma ? 1'b0            : dma_bus.wvalid;
    assign dma_req.wlast      = CoherentDma ? dma_bus.wlast   : 1'b0;
    assign legacy_dma.wlast   = CoherentDma ? 1'b0            : dma_bus.wlast;
    assign dma_req.wstrb      = CoherentDma ? dma_bus.wstrb   : '0;
    assign legacy_dma.wstrb   = CoherentDma ? '0              : dma_bus.wstrb;
    assign dma_req.wdata      = CoherentDma ? dma_bus.wdata   : '0;
    assign legacy_dma.wdata   = CoherentDma ? '0              : dma_bus.wdata;
    assign dma_req.rready     = CoherentDma ? dma_bus.rready  : 1'b0;
    assign legacy_dma.rready  = CoherentDma ? 1'b0            : dma_bus.rready;
    assign dma_req.bready     = CoherentDma ? dma_bus.bready  : 1'b0;
    assign legacy_dma.bready  = CoherentDma ? 1'b0            : dma_bus.bready;
    assign dma_req.ar.valid   = CoherentDma ? dma_bus.arvalid : 1'b0;
    assign legacy_dma.arvalid = CoherentDma ? 1'b0            : dma_bus.arvalid;
    assign dma_req.ar.addr    = CoherentDma ? dma_bus.araddr  : '0;
    assign legacy_dma.araddr  = CoherentDma ? '0              : dma_bus.araddr;
    assign dma_req.ar.burst   = CoherentDma ? dma_bus.arburst : '0;
    assign legacy_dma.arburst = CoherentDma ? '0              : dma_bus.arburst;
    assign dma_req.ar.len     = CoherentDma ? dma_bus.arlen   : '0;
    assign legacy_dma.arlen   = CoherentDma ? '0              : dma_bus.arlen;
    assign dma_req.ar.size    = CoherentDma ? dma_bus.arsize  : '0;
    assign legacy_dma.arsize  = CoherentDma ? '0              : dma_bus.arsize;
    assign dma_req.ar.cache   = CoherentDma ? dma_bus.arcache : '0;
    assign legacy_dma.arcache = CoherentDma ? '0              : dma_bus.arcache;
    assign dma_req.ar.id      = CoherentDma ? dma_bus.arid    : '0;
    assign legacy_dma.arid    = CoherentDma ? '0              : dma_bus.arid;
    assign dma_req.aw.valid   = CoherentDma ? dma_bus.awvalid : 1'b0;
    assign legacy_dma.awvalid = CoherentDma ? 1'b0            : dma_bus.awvalid;
    assign dma_req.aw.addr    = CoherentDma ? dma_bus.awaddr  : '0;
    assign legacy_dma.awaddr  = CoherentDma ? '0              : dma_bus.awaddr;
    assign dma_req.aw.burst   = CoherentDma ? dma_bus.awburst : '0;
    assign legacy_dma.awburst = CoherentDma ? '0              : dma_bus.awburst;
    assign dma_req.aw.len     = CoherentDma ? dma_bus.awlen   : '0;
    assign legacy_dma.awlen   = CoherentDma ? '0              : dma_bus.awlen;
    assign dma_req.aw.size    = CoherentDma ? dma_bus.awsize  : '0;
    assign legacy_dma.awsize  = CoherentDma ? '0              : dma_bus.awsize;
    assign dma_req.aw.cache   = CoherentDma ? dma_bus.awcache : '0;
    assign legacy_dma.awcache = CoherentDma ? '0              : dma_bus.awcache;
    assign dma_req.aw.id      = CoherentDma ? dma_bus.awid    : '0;
    assign legacy_dma.awid    = CoherentDma ? '0              : dma_bus.awid;
    assign dma_bus.arready    = CoherentDma ? dma_rsp.arready : legacy_dma.arready;
    assign dma_bus.awready    = CoherentDma ? dma_rsp.awready : legacy_dma.awready;
    assign dma_bus.wready     = CoherentDma ? dma_rsp.wready  : legacy_dma.wready;
    assign dma_bus.rid        = CoherentDma ? dma_rsp.rid     : legacy_dma.rid;
    assign dma_bus.rvalid     = CoherentDma ? dma_rsp.rvalid  : legacy_dma.rvalid;
    assign dma_bus.rlast      = CoherentDma ? dma_rsp.rlast   : legacy_dma.rlast;
    assign dma_bus.rresp      = CoherentDma ? dma_rsp.rresp   : legacy_dma.rresp;
    assign dma_bus.rdata      = CoherentDma ? dma_rsp.rdata   : legacy_dma.rdata;
    assign dma_bus.bid        = CoherentDma ? dma_rsp.bid     : legacy_dma.bid;
    assign dma_bus.bvalid     = CoherentDma ? dma_rsp.bvalid  : legacy_dma.bvalid;
    assign dma_bus.bresp      = CoherentDma ? dma_rsp.bresp   : legacy_dma.bresp;
  end else begin : g_no_io
    wire unused_dma_rsp = &{1'b0, dma_rsp};
    assign dma_req = '0;
    rapt_axi4_dma_idle idle (.dma(legacy_dma));
  end

  rapt_soc_bus #(
      .XLEN(XLEN),
      .WithDdr(WithDdr),
      .WithPeripheral(WithPeripheral),
      .WithRtc(WithRtc),
      .WithLocalVirtioNet(WithLocalVirtioNet),
      .WithQemuBridge(WithQemuBridge),
      .With2dBlitter(With2dBlitter),
      .WithLocalVirtioBlk(WithLocalVirtioBlk),
      .VblkBackingBase(VblkBackingBase),
      .VblkCapacitySectors(VblkCapacitySectors),
      .VblkReadOnly(VblkReadOnly),
      .CoherentDma(CoherentDma),
      .RamBytes(RamBytes),
      .ClockHz(ClockHz),
      .RomFile(RomFile)
  ) bus (
      .clk(clk),
      .reset(reset),
      .cold_reset_i(cold_reset_i),
      .quiesce_req_i(bus_quiesce_req),
      .reset_cause_i(reset_cause_word),
`ifdef RAPT_SAMPLING
      .uart_rx(1'b1),
`else
      .uart_rx(uart_rx),
`endif
      .uart_tx(uart_tx),
      .uart_irq(uart_irq),
      .rtc_irq(rtc_irq),
      .blitter_irq_o(blitter_irq),
      .vblk_irq_o(vblk_irq),
      .dma_blitter,
      .dma_vblk,
      .sw_reset_req_o(bus_sw_reset_req),
      .sw_poweroff_o(sw_poweroff_o),
      .peripheral_rd(peripheral_rd),
      .peripheral_wr(peripheral_wr),
      .peripheral_raddr(peripheral_raddr),
      .peripheral_waddr(peripheral_waddr),
      .peripheral_wdata(peripheral_wdata),
      .peripheral_wstrb(peripheral_wstrb),
      .peripheral_rdata(peripheral_rdata),
      .vnet_req_valid_o(vnet_req_valid),
      .vnet_req_write_o(vnet_req_write),
      .vnet_req_addr_o(vnet_req_addr),
      .vnet_req_size_o(vnet_req_size),
      .vnet_req_wdata_o(vnet_req_wdata),
      .vnet_req_wstrb_o(vnet_req_wstrb),
      .vnet_resp_valid_i(vnet_resp_valid),
      .vnet_resp_rdata_i(vnet_resp_rdata),
      .vnet_resp_err_i(vnet_resp_err),
      .bridge_req_valid_o(bridge_req_valid),
      .bridge_req_write_o(bridge_req_write),
      .bridge_req_addr_o(bridge_req_addr),
      .bridge_req_size_o(bridge_req_size),
      .bridge_req_wdata_o(bridge_req_wdata),
      .bridge_req_wstrb_o(bridge_req_wstrb),
      .bridge_resp_valid_i(bridge_resp_valid),
      .bridge_resp_rdata_i(bridge_resp_rdata),
      .bridge_resp_err_i(bridge_resp_err),
      .external_write_valid_o(ext_wr_valid),
      .external_write_pending_o(ext_wr_pending),
      .external_write_first_o(ext_wr_first),
      .external_write_last_o(ext_wr_last),
      .idle_o(bus_idle),
      .io_mmio_i(mmio_req),
      .io_mmio_o(mmio_rsp),
`ifdef RAPT_SAMPLING
      .cpu(memory_bus),
`else
      .cpu(cpu),
`endif
      .dma(legacy_dma),
      .ddr(ddr)
  );

  // Two-stage SW + WDT reset stretcher (cold_reset_i domain): gate new bus
  // requests and wait up to ResetQuiesceCycles (~1 s on FPGA) for bus_idle so
  // DDR4 MIG drains cleanly and preserves the warm-reboot bundle; escalate to
  // a full hard reset (wdt_reset_req_o) only if the bus truly deadlocks.
  wire wdt_req_rise = core_wdt_reset_req && !wdt_req_prev_q;
  always_ff @(posedge clk) begin
    if (cold_reset_i) begin
      sw_rst_q            <= SwRstIdle;
      sw_rst_cnt_q        <= '0;
      rst_from_wdt_q      <= 1'b0;
      wdt_req_prev_q      <= 1'b0;
      last_reset_cause_q  <= CauseCold;
      wdt_warm_cnt_q      <= 8'd0;
      hard_fallback_cnt_q <= 8'd0;
    end else begin
      wdt_req_prev_q <= core_wdt_reset_req;
      case (sw_rst_q)
        SwRstIdle: begin
          if (!reset && bus_sw_reset_req) begin
            rst_from_wdt_q <= 1'b0;
            if (bus_idle) begin
              sw_rst_q           <= SwRstWarmPulse;
              sw_rst_cnt_q       <= RstCntW'(255);
              last_reset_cause_q <= CauseSwWarm;
            end else begin
              sw_rst_q     <= SwRstQuiesce;
              sw_rst_cnt_q <= RstCntW'(ResetQuiesceCycles);
            end
          end else if (!reset && wdt_req_rise) begin
            // The bus still accepts requests in this cycle. Close it before
            // testing bus_idle.
            rst_from_wdt_q <= 1'b1;
            sw_rst_q       <= SwRstQuiesce;
            sw_rst_cnt_q   <= RstCntW'(ResetQuiesceCycles);
          end
        end
        SwRstQuiesce: begin
          if (bus_idle) begin
            sw_rst_q           <= SwRstWarmPulse;
            sw_rst_cnt_q       <= RstCntW'(255);
            last_reset_cause_q <= rst_from_wdt_q ? CauseWdtWarm : CauseSwWarm;
            if (rst_from_wdt_q && wdt_warm_cnt_q != 8'hff) wdt_warm_cnt_q <= wdt_warm_cnt_q + 8'd1;
          end else if (sw_rst_cnt_q == '0) begin
            sw_rst_q           <= SwRstHardPulse;
            sw_rst_cnt_q       <= RstCntW'(255);
            last_reset_cause_q <= rst_from_wdt_q ? CauseWdtHardFallback : CauseSwHardFallback;
            if (hard_fallback_cnt_q != 8'hff) hard_fallback_cnt_q <= hard_fallback_cnt_q + 8'd1;
          end else begin
            sw_rst_cnt_q <= sw_rst_cnt_q - RstCntW'(1);
          end
        end
        SwRstWarmPulse, SwRstHardPulse: begin
          if (sw_rst_cnt_q == '0) sw_rst_q <= SwRstIdle;
          else sw_rst_cnt_q <= sw_rst_cnt_q - RstCntW'(1);
        end
        default: sw_rst_q <= SwRstIdle;
      endcase
    end
  end

  assign warm_reset_req_o = (sw_rst_q == SwRstWarmPulse);
  assign wdt_reset_req_o  = (sw_rst_q == SwRstHardPulse);

`ifdef RAPT_SVA_ACTIVE
  // A warm reset does not reach the DDR controller, so no transfer may be open.
  always_ff @(posedge clk) begin
    if (!cold_reset_i && warm_reset_req_o) assert (bus_idle);
  end
`endif
endmodule
