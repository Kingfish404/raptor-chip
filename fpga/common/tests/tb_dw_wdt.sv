// Unit testbench for rapt_dw_wdt (snps,dw-wdt + Sticky Flight Recorder) and
// rapt_eth_rqio_mux backpressure decoupling under stalled VirtIO-Net RX.

module tb_dw_wdt;
  logic clk = 1'b0;
  always #10 clk = !clk;

  // --- DUT 1: DesignWare WDT + Sticky Flight Recorder (cluster peripheral) ---
  logic cold_reset = 1'b1;
  logic ext_soc_reset = 1'b1;
  wire  wdt_reset_req;
  wire  soc_reset = ext_soc_reset || wdt_reset_req;
  logic commit_fire = 1'b0, wb_err = 1'b0, wdt_pause = 1'b0;
  wdt_bus_if #(.XLEN(`RAPT_XLEN)) wdt_bus ();
  wire wdt_irq = wdt_bus.irq;
  assign wdt_reset_req = wdt_bus.reset_req;

  rapt_dw_wdt #(
      .XLEN(`RAPT_XLEN),
      .MinTopShift(4),
      .MinResetCycles(16),
      .TickDiv(1)
  ) u_wdt (
      .clock(clk),
      .reset(soc_reset),
      .cold_reset_i(cold_reset),
      .pause_i(wdt_pause),
      .commit_fire_i(commit_fire),
      .writeback_error_i(wb_err),
      .wdt_bus(wdt_bus)
  );

  // --- DUT 2: rapt_eth_rqio_mux (UdpMode=1) with vnet_rx_ready_i stuck at 0 ---
  localparam logic [47:0] BridgeMac = 48'h0215_5041_5202;
  localparam logic [31:0] BridgeIp  = 32'h0a00_0002;
  localparam logic [15:0] RqioPort  = 16'd9885;
  logic [7:0] mac_rx_data = '0, mac_tx_data;
  logic mac_rx_valid = 1'b0, mac_rx_last = 1'b0, mac_rx_ready;
  logic mac_tx_valid, mac_tx_last;
  logic [7:0] rqio_rx_data, vnet_rx_data;
  logic rqio_rx_valid, rqio_rx_last, vnet_rx_valid, vnet_rx_last;
  logic vnet_rx_ready = 1'b0;

  rapt_eth_rqio_mux #(
      .UdpMode(1'b1),
      .BridgeMac(BridgeMac),
      .BridgeIp(BridgeIp),
      .RqioUdpPort(RqioPort)
  ) u_mux (
      .clk(clk),
      .reset(cold_reset),
      .mac_rx_data_i(mac_rx_data),
      .mac_rx_valid_i(mac_rx_valid),
      .mac_rx_last_i(mac_rx_last),
      .mac_rx_ready_o(mac_rx_ready),
      .mac_tx_data_o(mac_tx_data),
      .mac_tx_valid_o(mac_tx_valid),
      .mac_tx_last_o(mac_tx_last),
      .mac_tx_ready_i(1'b1),
      .rqio_rx_data_o(rqio_rx_data),
      .rqio_rx_valid_o(rqio_rx_valid),
      .rqio_rx_last_o(rqio_rx_last),
      .rqio_rx_ready_i(1'b1),
      .rqio_tx_data_i(8'h00),
      .rqio_tx_valid_i(1'b0),
      .rqio_tx_last_i(1'b0),
      .rqio_tx_ready_o(),
      .vnet_rx_data_o(vnet_rx_data),
      .vnet_rx_valid_o(vnet_rx_valid),
      .vnet_rx_last_o(vnet_rx_last),
      .vnet_rx_ready_i(vnet_rx_ready),
      .vnet_tx_data_i(8'h00),
      .vnet_tx_valid_i(1'b0),
      .vnet_tx_last_i(1'b0),
      .vnet_tx_ready_o()
  );

  task automatic wdt_write(input logic [8:0] addr, input logic [31:0] data);
    @(negedge clk);
    wdt_bus.awaddr = `RAPT_XLEN'(32'h1000_a000) + `RAPT_XLEN'(addr);
    wdt_bus.wdata  = `RAPT_XLEN'(data);
    wdt_bus.wstrb  = (`RAPT_XLEN / 8)'(8'h0f);
    wdt_bus.wvalid = 1'b1;
    @(posedge clk);
    @(negedge clk);
    wdt_bus.wvalid = 1'b0;
  endtask

  task automatic wdt_read(input logic [8:0] addr, output logic [31:0] data);
    @(negedge clk);
    wdt_bus.araddr    = `RAPT_XLEN'(32'h1000_a000) + `RAPT_XLEN'(addr);
    wdt_bus.ar_commit = 1'b1;
    #1;
    data = wdt_bus.rdata[31:0];
    @(posedge clk);
    @(negedge clk);
    wdt_bus.ar_commit = 1'b0;
  endtask

  byte unsigned arp_reply[64];
  int arp_reply_len = 0;
  bit arp_reply_seen = 1'b0;
  byte unsigned rqio_payload[64];
  int rqio_len = 0;
  bit rqio_seen = 1'b0;

  always @(posedge clk) begin
    if (!cold_reset) begin
      if (mac_tx_valid) begin
        if (arp_reply_len < 64) arp_reply[arp_reply_len] <= mac_tx_data;
        arp_reply_len <= arp_reply_len + 1;
        if (mac_tx_last) arp_reply_seen <= 1'b1;
      end
      if (rqio_rx_valid) begin
        if (rqio_len < 64) rqio_payload[rqio_len] <= rqio_rx_data;
        rqio_len <= rqio_len + 1;
        if (rqio_rx_last) rqio_seen <= 1'b1;
      end
    end
  end

  task automatic send_eth_frame(input byte unsigned frame[64], input int len);
    int wait_cyc;
    for (int i = 0; i < len; i++) begin
      @(negedge clk);
      mac_rx_data  = frame[i];
      mac_rx_valid = 1'b1;
      mac_rx_last  = (i == len - 1);
      wait_cyc = 0;
      do begin
        @(posedge clk);
        wait_cyc++;
        if (wait_cyc > 32) $fatal(1, "mac_rx_ready stalled at byte %0d!", i);
      end while (!mac_rx_ready);
    end
    @(negedge clk);
    mac_rx_valid = 1'b0;
    mac_rx_last  = 1'b0;
  endtask

  initial begin
    logic [31:0] v, snap_c, snap_idle, snap_up;
    int pulse_len;
    byte unsigned pkt[64];

    wdt_bus.araddr = '0;
    wdt_bus.ar_commit = 1'b0;
    wdt_bus.awaddr = '0;
    wdt_bus.wdata = '0;
    wdt_bus.wstrb = '0;
    wdt_bus.wvalid = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    cold_reset    = 1'b0;
    ext_soc_reset = 1'b0;

    // 1. Verify mainline snps,dw-wdt identification & Flight Recorder magic
    wdt_read(9'h0f4, v);
    if (v != 32'h10ff_1e40) $fatal(1, "COMP_PARAMS_1=%h", v);
    wdt_read(9'h0f8, v);
    if (v != 32'h3130_392a) $fatal(1, "COMP_VERSION=%h", v);
    wdt_read(9'h0fc, v);
    if (v != 32'h4457_0120) $fatal(1, "COMP_TYPE=%h", v);
    wdt_read(9'h100, v);
    if (v != 32'h5246_5231) $fatal(1, "FR_MAGIC=%h", v);
    wdt_read(9'h138, v);
    if (v != 32'd1) $fatal(1, "FR_TICK_DIV=%h", v);

    // 2. Verify pause_i freezes WDT counter (debug halt anti-false-timeout)
    wdt_write(9'h004, 32'h0000_0000);  // TOP=0 -> 2^4 - 1 = 15 cycles
    wdt_pause = 1'b1;
    wdt_write(9'h000, 32'h0000_001f);  // EN=1, RMOD=1, RPL=7
    repeat (32) @(posedge clk);
    if (wdt_irq || wdt_reset_req)
      $fatal(1, "WDT fired while pause_i=1: irq=%b rst=%b", wdt_irq, wdt_reset_req);
    wdt_pause = 1'b0;

    // 2b. Verify RMOD=1 pretimeout IRQ + EOI clear + kick prevents reset
    repeat (18) @(posedge clk);
    if (!wdt_irq || wdt_reset_req)
      $fatal(1, "expected pretimeout irq without reset: irq=%b rst=%b", wdt_irq, wdt_reset_req);
    wdt_read(9'h010, v);
    if (v != 32'd1) $fatal(1, "WDT_STAT=%h", v);
    wdt_read(9'h014, v);  // EOI clears IRQ
    @(posedge clk);
    if (wdt_irq) $fatal(1, "WDT_EOI failed to clear IRQ");
    wdt_write(9'h00c, 32'h0000_0076);  // kick restarts counter
    wdt_write(9'h000, 32'h0000_0000);  // disable

    // 3. Record 10 commits, then stall CPU and let RMOD=0 WDT expire -> hard reset
    for (int i = 0; i < 10; i++) begin
      @(negedge clk);
      commit_fire = 1'b1;
      @(posedge clk);
    end
    @(negedge clk);
    commit_fire = 1'b0;

    wdt_write(9'h004, 32'h0000_0001);  // TOP=1 -> 31 cycles
    wdt_write(9'h000, 32'h0000_001d);  // EN=1, RMOD=0, RPL=7
    repeat (40) begin
      @(posedge clk);
      if (wdt_reset_req) break;
    end
    if (!wdt_reset_req) $fatal(1, "WDT failed to assert wdt_reset_req_o");

    pulse_len = 0;
    while (wdt_reset_req) begin
      pulse_len++;
      @(posedge clk);
      if (pulse_len > 300) $fatal(1, "WDT reset pulse stuck high");
    end
    if (pulse_len != 256) $fatal(1, "expected 256-cycle pulse for RPL=7, got %0d", pulse_len);

    // 4. Verify Sticky Flight Recorder survived WDT soc_reset while live counters reset!
    wdt_read(9'h104, v);
    if (v[0] !== 1'b1 || v[2] !== 1'b1 || v[15:8] !== 8'd1)
      $fatal(1, "unexpected FR_STATUS after WDT reset: %h", v);
    wdt_read(9'h120, snap_c);
    wdt_read(9'h128, snap_idle);
    wdt_read(9'h12c, snap_up);
    if (snap_c != 32'd10 || snap_idle < 32'd30 || snap_up < 32'd40)
      $fatal(1, "bad FR snapshot: commit=%0d idle=%0d up=%0d", snap_c, snap_idle, snap_up);
    wdt_read(9'h108, v);
    if (v != 32'd0) $fatal(1, "live commit counter did not reset: %0d", v);

    // 5. Pulse writeback_error and verify sticky bit + count + W1C clear
    @(negedge clk);
    wb_err = 1'b1;
    @(posedge clk);
    @(negedge clk);
    wb_err = 1'b0;
    wdt_read(9'h104, v);
    if (v[1] !== 1'b1 || v[23:16] !== 8'd1) $fatal(1, "FR wb_err missing: %h", v);
    wdt_write(9'h104, 32'h8000_0000);
    wdt_read(9'h104, v);
    if (v[23:0] != 24'd0) $fatal(1, "FR W1C clear failed: %h", v);

    // 6. Verify rapt_eth_rqio_mux decouples ARP + RQIO from stalled vnet_rx_ready_i == 0
    for (int i = 0; i < 64; i++) pkt[i] = 8'h00;
    // (a) Guest unicast IPv4 frame -> must drop cleanly without stalling mac_rx_ready
    pkt[0] = 8'h02;
    pkt[1] = 8'h52;
    pkt[2] = 8'h41;
    pkt[3] = 8'h50;
    pkt[4] = 8'h15;
    pkt[5] = 8'h01;
    pkt[12] = 8'h08;
    pkt[13] = 8'h00;
    send_eth_frame(pkt, 60);

    // (b) Broadcast ARP request for BridgeIp while vnet_rx_ready == 0!
    for (int i = 0; i < 64; i++) pkt[i] = 8'h00;
    for (int i = 0; i < 6; i++) pkt[i] = 8'hff;
    pkt[6] = 8'haa;
    pkt[7] = 8'hbb;
    pkt[8] = 8'hcc;
    pkt[9] = 8'hdd;
    pkt[10] = 8'hee;
    pkt[11] = 8'h01;
    pkt[12] = 8'h08;
    pkt[13] = 8'h06;  // ARP
    pkt[14] = 8'h00;
    pkt[15] = 8'h01;  // HTYPE=Eth
    pkt[16] = 8'h08;
    pkt[17] = 8'h00;  // PTYPE=IPv4
    pkt[18] = 8'h06;
    pkt[19] = 8'h04;  // HLEN=6, PLEN=4
    pkt[20] = 8'h00;
    pkt[21] = 8'h01;  // OPER=Request
    pkt[22] = 8'haa;
    pkt[23] = 8'hbb;
    pkt[24] = 8'hcc;
    pkt[25] = 8'hdd;
    pkt[26] = 8'hee;
    pkt[27] = 8'h01;
    pkt[28] = 8'h0a;
    pkt[29] = 8'h00;
    pkt[30] = 8'h00;
    pkt[31] = 8'h01;  // Peer SPA
    pkt[38] = BridgeIp[31:24];
    pkt[39] = BridgeIp[23:16];
    pkt[40] = BridgeIp[15:8];
    pkt[41] = BridgeIp[7:0];  // TPA == BridgeIp
    send_eth_frame(pkt, 60);
    repeat (80) @(posedge clk);
    if (!arp_reply_seen || arp_reply_len != 60 || arp_reply[21] != 8'h02)
      $fatal(
          1,
          "hardware ARP failed under vnet_rx_ready=0: seen=%b len=%0d op=%h",
          arp_reply_seen,
          arp_reply_len,
          arp_reply[21]
      );

    // (c) UDP RQIO management frame to BridgeMac:RqioPort while vnet_rx_ready == 0!
    for (int i = 0; i < 64; i++) pkt[i] = 8'h00;
    pkt[0] = BridgeMac[7:0];
    pkt[1] = BridgeMac[15:8];
    pkt[2] = BridgeMac[23:16];
    pkt[3] = BridgeMac[31:24];
    pkt[4] = BridgeMac[39:32];
    pkt[5] = BridgeMac[47:40];
    pkt[6] = 8'haa;
    pkt[7] = 8'hbb;
    pkt[8] = 8'hcc;
    pkt[9] = 8'hdd;
    pkt[10] = 8'hee;
    pkt[11] = 8'h01;
    pkt[12] = 8'h08;
    pkt[13] = 8'h00;  // IPv4
    pkt[14] = 8'h45;
    pkt[23] = 8'd17;  // IPv4 IHL=5, UDP
    pkt[26] = 8'h0a;
    pkt[27] = 8'h00;
    pkt[28] = 8'h00;
    pkt[29] = 8'h01;
    pkt[30] = BridgeIp[31:24];
    pkt[31] = BridgeIp[23:16];
    pkt[32] = BridgeIp[15:8];
    pkt[33] = BridgeIp[7:0];
    pkt[34] = RqioPort[15:8];
    pkt[35] = RqioPort[7:0];
    pkt[36] = RqioPort[15:8];
    pkt[37] = RqioPort[7:0];
    pkt[38] = 8'h00;
    pkt[39] = 8'h18;  // udp len = 24 (8 hdr + 16 payload)
    for (int i = 0; i < 16; i++) pkt[42+i] = 8'(8'h50 + i);
    send_eth_frame(pkt, 60);
    repeat (10) @(posedge clk);
    if (!rqio_seen || rqio_len != 16 || rqio_payload[0] != 8'h50 || rqio_payload[15] != 8'h5f)
      $fatal(1, "RQIO UDP blocked under vnet_rx_ready=0: seen=%b len=%0d", rqio_seen, rqio_len);

    $display(
        "PASS: rapt_dw_wdt (snps,dw-wdt + Sticky Flight Recorder) & eth_rqio_mux ARP/RQIO decoupling");
    $finish;
  end
endmodule
