`include "rapt.svh"
`include "rapt_soc_if.svh"

// Real harts, VirtIO NIC and QEMU Ethernet tunnel, with native BRAM or
// backpressured AXI DDR. The host and completion peripheral are test models.
module tb_io_coherent_dma #(
    parameter bit WriteBack = 1'b1,
    parameter bit WithDdr = 0
);
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  logic clk = 0, reset = 1;
  always #5 clk = !clk;
  axi4_if #(.XLEN(XLEN)) ddr ();
  logic [7:0] rx_data, tx_data;
  logic rx_valid, rx_last, rx_ready, tx_valid, tx_last, peripheral_wr, wb_error;
  logic [15:0] raddr, waddr;
  logic [31:0] wdata;
  logic [3:0] flags;
  rapt_fpga_soc #(
      .CoherentDma(1),
      .WithDdr(WithDdr),
      .WithLocalVirtioNet(1),
      .WithQemuBridge(1),
      .WithPeripheral(1),
      .SocL1dWriteBack(WriteBack),
      .RamBytes(8192),
      .RomFile("")
  ) dut (
      .clk,
      .reset,
      .cold_reset_i(reset),
      .uart_rx(1'b1),
      .uart_tx(),
      .writeback_error(wb_error),
      .wdt_reset_req_o(),
      .warm_reset_req_o(),
      .sw_poweroff_o(),
      .peripheral_rd(),
      .peripheral_wr,
      .peripheral_raddr(raddr),
      .peripheral_waddr(waddr),
      .peripheral_wdata(wdata),
      .peripheral_wstrb(),
      .peripheral_rdata({31'b0, flags[raddr[3:2]]}),
      .peripheral_irq(1'b0),
      .eth_link_up_i(1'b1),
      .eth_rx_data_i(rx_data),
      .eth_rx_valid_i(rx_valid),
      .eth_rx_last_i(rx_last),
      .eth_rx_ready_o(rx_ready),
      .eth_tx_data_o(tx_data),
      .eth_tx_valid_o(tx_valid),
      .eth_tx_last_o(tx_last),
      .eth_tx_ready_i(1'b1),
      .bridge_use_slip_i(1'b0),
      .slip_rx_data_i('0),
      .slip_rx_valid_i(1'b0),
      .slip_rx_ready_o(),
      .slip_tx_data_o(),
      .slip_tx_valid_o(),
      .slip_tx_ready_i(1'b1),
      .ddr
  );
  if (WithDdr) begin : g_ddr
    ddr_model #(
        .XLEN(XLEN),
        .MemBytes(8192)
    ) memory (
        .clk,
        .reset,
        .axi(ddr)
    );
  end

  byte unsigned packet[128], received[128];
  int tx_length, tx_frames, last_length;
  bit exchanged;
  logic [2:0] dirty_seen;
  bit reservation_seen;
  wire [XLEN-1:0] probe_addr = dut.core.core_l2.probe_addr;
  always @(posedge clk) begin
    if (reset) flags <= dut.core.NHARTS == 1 ? 4'b1010 : '0;
    else begin
      if (wb_error) $fatal(1, "writeback error");
      if (dut.core.core_l2.probe_release_valid && dut.core.core_l2.probe_release_ready) begin
        case (probe_addr[8:6])
          0: dirty_seen[0] <= 1'b1;
          2: dirty_seen[1] <= 1'b1;
          3: dirty_seen[2] <= 1'b1;
          default: ;
        endcase
      end
      if (dut.core.core_l2.probe_valid && probe_addr == XLEN'('h80000100)
          && dut.core.core.memory_subsystem.l1d_cache.reservation_valid)
        reservation_seen <= 1;
      if (tx_valid) begin
        received[tx_length] = tx_data;
        if (tx_last) begin
          last_length = tx_length + 1;
          tx_length = 0;
          tx_frames++;
        end else tx_length++;
      end
      if (peripheral_wr && waddr < 16) flags[waddr[3:2]] <= wdata[0];
      if (peripheral_wr && waddr == 16) begin
        if (wdata != 1 || !exchanged || !reservation_seen)
          $fatal(
              1,
              "CPU result %h, exchanged %b, active LR probed %b",
              wdata,
              exchanged,
              reservation_seen
          );
        if (dut.core.CoreL1dWriteBack && dirty_seen != 3'b111)
          $fatal(1, "expected dirty read/full/partial releases, got %b", dirty_seen);
        $display("PASS: coherent DMA RX/TX, byte merge and LR/SC, RV%0d harts=%0d L2=%0d", XLEN,
                 dut.core.NHARTS, rapt_pkg::L2LinkConfig.cache);
        $finish;
      end
    end
  end

  task automatic send_frame(input int length);
    for (int i = 0; i < length; i++) begin
      @(negedge clk);
      rx_data = packet[i];
      rx_valid = 1;
      rx_last = i == length - 1;
      do @(posedge clk); while (!rx_ready);
    end
    @(negedge clk);
    rx_valid = 0;
    rx_last = 0;
  endtask

  task automatic rqio(input byte kind, input int seq, input int length, input int address);
    for (int i = 0; i < 12; i++) packet[i] = 8'(i);
    packet[12] = 'h88;
    packet[13] = 'hb5;
    packet[14] = 'h52;
    packet[15] = 'h51;
    packet[16] = 1;
    packet[17] = kind;
    packet[18] = 8'(seq);
    packet[19] = 8'(seq >> 8);
    packet[20] = 8'(length);
    packet[21] = 0;
    for (int i = 0; i < 8; i++) packet[22+i] = 8'(64'(unsigned'(address)) >> (8 * i));
  endtask

  int frames_read;
  task automatic receive_frame;
    wait (tx_frames > frames_read);
    @(negedge clk);
    frames_read++;
  endtask

  task automatic dma_write(input int addr, input int count, input byte fill);
    rqio(6, 3, count, addr);
    for (int i = 0; i < count; i++) packet[30+i] = fill;
    if (count == 2) packet[31] = 'hbe;
    send_frame(30 + count);
    receive_frame();
    if (received[17] != 5 || received[22] != 0) $fatal(1, "DMA write %h failed", addr);
  endtask

  task automatic reply_mmio(input int seq);
    rqio(2, seq, 0, 0);
    for (int i = 0; i < 8; i++) packet[26+i] = 8'(64'h76543210 >> (8 * i));
    send_frame(34);
  endtask

  initial begin
    int fd, count, seq;
    string rom;
    byte unsigned code[2048];
    if (!$value$plusargs("ROM=%s", rom)) $fatal(1, "missing ROM");
    fd = $fopen(rom, "rb");
    if (fd == 0) $fatal(1, "could not open %s", rom);
    count = $fread(code, fd);
    $fclose(fd);
    #1;
    for (int i = 0; i < count; i++) dut.bus.rom[i/Bytes][(i%Bytes)*8+:8] = code[i];
    repeat (8) @(negedge clk);
    reset = 0;

    receive_frame();
    if (received[17] != 1 || received[20][0]) $fatal(1, "expected parked MMIO read");
    seq = int'({received[19], received[18]});
    rqio(3, 2, 68, 'h80000000);
    send_frame(30);
    receive_frame();
    if (received[17] != 4 || received[22] != 0 || last_length < 94) $fatal(1, "DMA read failed");
    for (int i = 0; i < 68; i++) begin
      if (received[26+i] != 8'((32'h11223300 + i / 4) >> (8 * (i % 4))))
        $fatal(1, "DMA read byte %0d = %h", i, received[26+i]);
    end
    dma_write('h80000080, 64, 'h5a);
    dma_write('h800000c1, 2, 'hef);
    dma_write('h80000100, 1, 'h13);
    reply_mmio(seq);
    receive_frame();
    if (received[17] != 1 || !received[20][0]) $fatal(1, "expected parked MMIO write");
    seq = int'({received[19], received[18]});
    rqio(3, 4, 4, 'h800000c0);
    send_frame(30);
    receive_frame();
    if ({received[29], received[28], received[27], received[26]} != 32'h11beef30)
      $fatal(1, "host readback of partial write failed");
    reply_mmio(seq);

    receive_frame();
    if (last_length != 20) $fatal(1, "VirtIO TX length %0d", last_length);
    for (int i = 0; i < 20; i++) begin
      if (received[i] != 8'('ha0 + i)) $fatal(1, "VirtIO TX byte %0d = %h", i, received[i]);
      packet[i] = 8'('h40 + i);
    end
    send_frame(20);
    exchanged = 1;
  end
  initial begin
    repeat (150000) @(posedge clk);
    $fatal(1, "DMA watchdog, completed TX frames %0d peripheral flags %b", tx_frames, flags);
  end
endmodule
