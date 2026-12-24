`timescale 1ns / 1ps
`include "ddr_model.svh"

module tb_fpga_boot #(
    parameter bit WithPeripheral = 0,
    parameter bit WithLocalVirtioNet = 0,
    parameter bit WithQemuBridge = 0,
    parameter bit WithJtagDebug = 0
);
  localparam int BitClocks = ((`FPGA_CLOCK_HZ + 115200 * 8) / (115200 * 16)) * 16;
  logic clk = 0, reset = 1, rx = 1, tx, writeback_error;
  logic wdt_reset_req, warm_reset_req, sw_poweroff;
  logic soc_reset_s0_q = 1'b1, soc_reset_s1_q = 1'b1, soc_reset_q = 1'b1;
  wire ddr_reset = reset || wdt_reset_req;
  always_ff @(posedge clk) begin
    soc_reset_s0_q <= reset || wdt_reset_req || warm_reset_req;
    soc_reset_s1_q <= soc_reset_s0_q;
    soc_reset_q <= soc_reset_s1_q;
  end
  always #5 clk = ~clk;
  axi4_if #(.DataW(`RAPT_XLEN)) ddr ();
  rapt_fpga_soc #(
      .WithDdr(`FPGA_DDR),
      .WithPeripheral(WithPeripheral),
      .WithLocalVirtioNet(WithLocalVirtioNet),
      .WithQemuBridge(WithQemuBridge),
      .WithJtagDebug(WithJtagDebug),
      .With2dBlitter(`FPGA_2D_BLITTER),
      .WithLocalVirtioBlk(`FPGA_LOCAL_VIRTIO_BLK),
      .RamBytes(`FPGA_RAM_BYTES),
      .ClockHz(`FPGA_CLOCK_HZ),
      .RomFile(`FPGA_ROM_FILE)
  ) dut (
      .clk,
      .reset(soc_reset_q),
      .cold_reset_i(reset),
      .peripheral_rd(),
      .peripheral_wr(),
      .peripheral_raddr(),
      .peripheral_waddr(),
      .peripheral_wdata(),
      .peripheral_wstrb(),
      .peripheral_rdata(32'b0),
      .peripheral_irq(1'b0),
      .eth_link_up_i(1'b0),
      .eth_rx_data_i(8'h00),
      .eth_rx_valid_i(1'b0),
      .eth_rx_last_i(1'b0),
      .eth_rx_ready_o(),
      .eth_tx_data_o(),
      .eth_tx_valid_o(),
      .eth_tx_last_o(),
      .eth_tx_ready_i(1'b1),
      .bridge_use_slip_i(1'b0),
      .slip_rx_data_i(8'h00),
      .slip_rx_valid_i(1'b0),
      .slip_rx_ready_o(),
      .slip_tx_data_o(),
      .slip_tx_valid_o(),
      .slip_tx_ready_i(1'b1),
      .uart_rx(rx),
      .uart_tx(tx),
      .writeback_error,
      .wdt_reset_req_o(wdt_reset_req),
      .warm_reset_req_o(warm_reset_req),
      .sw_poweroff_o(sw_poweroff),
`ifdef FPGA_WITH_JTAG_PINS
      .jtag_tck(1'b0),
      .jtag_tms(1'b1),
      .jtag_tdi(1'b0),
      .jtag_tdo(),
`endif
      .ddr
  );
  ddr_model memory (
      .clk,
      .reset(ddr_reset),
      .axi(ddr)
  );
  byte unsigned received[$];
  byte unsigned payload[4096];
  string payload_file;
  int payload_size;
  logic [31:0] crc;
  wire [`RAPT_XLEN-1:0] trace_araddr = dut.core.io_master_araddr;
  wire [2:0] trace_arsize = dut.core.io_master_arsize;
  wire [7:0] trace_arlen = dut.core.io_master_arlen;
  wire trace_arvalid = dut.core.io_master_arvalid;
  wire trace_arready = dut.core.io_master_arready;
  wire [1:0] trace_rresp = dut.core.io_master_rresp;
  wire trace_rvalid = dut.core.io_master_rvalid;
  wire trace_rready = dut.core.io_master_rready;
  initial begin
    if ($test$plusargs("TRACE")) begin
      $dumpfile("fpga_boot.vcd");
      $dumpvars(1, tb_fpga_boot);
    end
  end

  task automatic send_byte(input byte unsigned value);
    @(negedge clk);
    rx = 0;
    repeat (BitClocks) @(negedge clk);
    for (int i = 0; i < 8; i++) begin
      rx = value[i];
      repeat (BitClocks) @(negedge clk);
    end
    rx = 1;
    repeat (BitClocks) @(negedge clk);
  endtask
  task automatic send_word(input logic [31:0] value);
    for (int i = 0; i < 4; i++) send_byte(value[i*8+:8]);
  endtask
  task automatic header(input byte unsigned op, input logic [31:0] address,
                        input logic [31:0] count, input logic [31:0] checksum);
    send_byte("R");
    send_byte("A");
    send_byte("P");
    send_byte("T");
    send_byte(op);
    send_word(address);
    send_word(count);
    send_word(checksum);
  endtask
  task automatic expect_byte(input byte unsigned expected);
    byte unsigned actual;
    wait (received.size() != 0);
    actual = received.pop_front();
    if (actual != expected) begin
      // Allow the ROM's trap diagnostic to finish before stopping the test.
      repeat (500000) @(posedge clk);
      $fatal(1, "UART byte %h expected %h", actual, expected);
    end
  endtask
  task automatic expect_string(input string value);
    for (int i = 0; i < value.len(); i++) expect_byte(value[i]);
  endtask
  initial
    forever begin
      byte unsigned value;
      @(negedge tx);
      repeat (BitClocks / 2) @(posedge clk);
      if (tx !== 0) $fatal(1, "boot UART false start");
      for (int i = 0; i < 8; i++) begin
        repeat (BitClocks) @(posedge clk);
        value[i] = tx;
      end
      repeat (BitClocks) @(posedge clk);
      if (tx !== 1) $fatal(1, "boot UART framing");
      received.push_back(value);
      $write("%c", value);
    end
  always @(posedge clk) begin
    if (!reset && writeback_error) $fatal(1, "CPU writeback error");
    if (!reset && trace_rvalid && trace_rready && trace_rresp != 0)
      $display(
          "AXI read error: address=%h size=%d len=%d response=%d",
          dut.bus.ra_q,
          dut.bus.rsize_q,
          dut.bus.rlen_q,
          trace_rresp
      );
  end
  initial begin
    if (!$value$plusargs(
            "PAYLOAD=%s", payload_file
        ) || !$value$plusargs(
            "PAYLOAD_SIZE=%d", payload_size
        ) || payload_size > 4096)
      $fatal(1, "payload arguments required");
    $readmemh(payload_file, payload);
    repeat (20) @(negedge clk);
    reset = 0;
    expect_string($sformatf("Raptor %s RV%0d\r\nRAPT ready\r\n", `FPGA_BOARD_STRING, `RAPT_XLEN));
    // Invalid destination and corrupted transport checksum must be rejected.
    header(1, 'h20000000, 1, 0);
    expect_byte("E");
    expect_byte(2);
    header(1, 'h80000000, 1, 0);
    send_byte('h55);
    expect_byte("E");
    expect_byte(3);
    header(3, 'h80000000, 4096, 0);
    expect_byte("K");
    crc = '1;
    for (int i = 0; i < payload_size; i++) begin
      crc ^= {24'b0, payload[i]};
      for (int b = 0; b < 8; b++) crc = (crc >> 1) ^ (crc[0] ? 32'hedb88320 : 0);
    end
    header(1, 'h80000000, 32'(payload_size), ~crc);
    for (int i = 0; i < payload_size; i++) send_byte(payload[i]);
    expect_byte("K");
    header(2, 'h80000000, 0, 0);
    expect_byte("K");
    expect_string("FPGA PAYLOAD PASS\r\n");
    $display("PASS CPU boot RV%0d DDR=%0d: ROM, upload, CRC, RAM test, fence.i, payload",
             `RAPT_XLEN, `FPGA_DDR);
    $finish;
  end
  initial begin
    repeat (20_000_000) @(posedge clk);
    $fatal(1, "boot watchdog");
  end
endmodule
