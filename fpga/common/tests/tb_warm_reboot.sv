`timescale 1ns / 1ps
`include "ddr_model.svh"

// End-to-end RV64 DDR warm-reboot & two-stage WDT warm-reboot test:
//   1. Cold boot into BootROM (boot.c), upload an RWRM bundle via RAPT op 1
//      to 0x8001_0000 (2 segments: payload @ 0x8000_0000 + magic @ 0x8000_2000)
//      and boot it via RAPT op 4.
//   2. Payload boot #0 verifies cause==COLD, clobbers 0x8000_2000, and writes
//      0x7777 to SiFive Test Finisher (0x0010_0000).
//   3. Verifies rapt_fpga_soc pulses warm_reset_req_o (>= 256 cycles) while
//      wdt_reset_req_o stays 0 (ddr_model is NOT reset and retains DDR4 data).
//   4. With ZERO UART input, BootROM prints Reset cause: SW_WARM, auto-restores
//      both segments, and boots payload #1 (verifies cause==SW_WARM, sw_cnt==1,
//      restored magic==0xdeadbeef). Payload #1 then clobbers magic and arms WDT
//      at 0x1000_a000 (TOP=0, RMOD=0) without kicking.
//   5. WDT expires -> rapt_fpga_soc quiesces bus & pulses warm_reset_req_o
//      (keeping wdt_reset_req_o == 0, DDR4 preserved!), BootROM prints Reset
//      cause: WDT_WARM + Flight Recorder fields, auto-restores, and boots
//      payload #2 (verifies cause==WDT_WARM, wdt_warm_cnt==1, FR_STATUS wdt_rst
//      == 1 & wdt_reset_cnt == 1, restored magic==0xdeadbeef), then writes 0x5555.
module tb_warm_reboot;
  localparam int BitClocks = ((`FPGA_CLOCK_HZ + 115200 * 8) / (115200 * 16)) * 16;
  logic clk = 0, cold_reset = 1, rx = 1, tx, writeback_error;
  logic wdt_reset_req, warm_reset_req, sw_poweroff;
  logic soc_reset_s0_q = 1'b1, soc_reset_s1_q = 1'b1, soc_reset_q = 1'b1;
  wire ddr_reset = cold_reset || wdt_reset_req;
  int warm_pulse_cycles = 0;

  always_ff @(posedge clk) begin
    soc_reset_s0_q <= cold_reset || wdt_reset_req || warm_reset_req;
    soc_reset_s1_q <= soc_reset_s0_q;
    soc_reset_q <= soc_reset_s1_q;
    if (!cold_reset && wdt_reset_req) $fatal(1, "unexpected hard wdt_reset_req during warm reboot");
    if (!cold_reset && warm_reset_req) warm_pulse_cycles <= warm_pulse_cycles + 1;
  end
  always #5 clk = ~clk;

  axi4_if #(.DataW(`RAPT_XLEN)) ddr ();
  rapt_fpga_soc #(
      .WithDdr(1),
      .RamBytes(`FPGA_RAM_BYTES),
      .ClockHz(`FPGA_CLOCK_HZ),
      .ResetQuiesceCycles(1024),
      .WdtTickDiv(1),
      .RomFile(`FPGA_ROM_FILE)
  ) dut (
      .clk,
      .reset(soc_reset_q),
      .cold_reset_i(cold_reset),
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
      .ddr
  );
  ddr_model memory (
      .clk,
      .reset(ddr_reset),
      .axi(ddr)
  );

  byte unsigned received[$];
  byte unsigned bundle[4096];
  string bundle_file;
  int bundle_size;
  logic [31:0] crc;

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
                        input logic [31:0] count, input logic [31:0] checksum = 0);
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
      repeat (200000) @(posedge clk);
      $fatal(1, "UART byte %h ('%c') expected %h ('%c')", actual, actual, expected, expected);
    end
  endtask

  task automatic expect_string(input string value);
    for (int i = 0; i < value.len(); i++) expect_byte(value[i]);
  endtask

  task automatic expect_line_prefix(input string prefix);
    byte unsigned b;
    expect_string(prefix);
    do begin
      wait (received.size() != 0);
      b = received.pop_front();
    end while (b != 8'h0a);
  endtask

  initial
    forever begin
      byte unsigned value;
      @(negedge tx);
      repeat (BitClocks / 2) @(posedge clk);
      if (tx !== 0) $fatal(1, "UART false start");
      for (int i = 0; i < 8; i++) begin
        repeat (BitClocks) @(posedge clk);
        value[i] = tx;
      end
      repeat (BitClocks) @(posedge clk);
      if (tx !== 1) $fatal(1, "UART framing error");
      received.push_back(value);
      $write("%c", value);
    end

  always @(posedge clk) begin
    if (!soc_reset_q && writeback_error) $fatal(1, "CPU writeback error");
  end

  initial begin
    if (!$value$plusargs(
            "BUNDLE=%s", bundle_file
        ) || !$value$plusargs(
            "BUNDLE_SIZE=%d", bundle_size
        ) || bundle_size > 4096)
      $fatal(1, "BUNDLE and BUNDLE_SIZE required");
    $readmemh(bundle_file, bundle);
    repeat (20) @(negedge clk);
    cold_reset = 0;
    expect_string($sformatf("Raptor %s RV%0d\r\nRAPT ready\r\n", `FPGA_BOARD_STRING, `RAPT_XLEN));

    // Upload RWRM bundle to 0x8001_0000 and boot via op 4.
    crc = '1;
    for (int i = 0; i < bundle_size; i++) begin
      crc ^= {24'b0, bundle[i]};
      for (int b = 0; b < 8; b++) crc = (crc >> 1) ^ (crc[0] ? 32'hedb88320 : 0);
    end
    header(1, 32'h80010000, 32'(bundle_size), ~crc);
    for (int i = 0; i < bundle_size; i++) send_byte(bundle[i]);
    expect_byte("K");
    header(4, 32'h80010000, 0);
    expect_byte("K");

    // Boot #0 runs, clobbers RAM magic, triggers 0x7777 SW warm reboot.
    expect_string("WARM_BOOT_0\r\n");

    // Boot #1: SW_WARM auto-restores with ZERO UART input, then arms WDT!
    expect_string($sformatf("Raptor %s RV%0d\r\nRAPT ready\r\n", `FPGA_BOARD_STRING, `RAPT_XLEN));
    expect_string("Reset cause: SW_WARM sw=00000001 wdt_warm=00000000 hard=00000000\r\n");
    expect_string("Warm reboot: restoring...\r\nWarm reboot: booting...\r\n");
    expect_string("WARM_BOOT_1_SW_PASS\r\n");

    // Boot #2: WDT expires -> two-stage WDT_WARM preserves DDR4 and auto-restores!
    expect_string($sformatf("Raptor %s RV%0d\r\nRAPT ready\r\n", `FPGA_BOARD_STRING, `RAPT_XLEN));
    expect_line_prefix("Reset cause: WDT_WARM sw=00000001 wdt_warm=00000001 hard=00000000 fr=");
    expect_string("Warm reboot: restoring...\r\nWarm reboot: booting...\r\n");
    expect_string("WARM_BOOT_2_WDT_PASS\r\n");

    // Wait for payload #2 to write 0x5555 poweroff.
    wait (sw_poweroff);
    repeat (20) @(posedge clk);
    if (warm_pulse_cycles < 512)
      $fatal(1, "expected 2 warm reset pulses (>=512 cycles), got %0d", warm_pulse_cycles);
    if (warm_reset_req || wdt_reset_req) $fatal(1, "reset request asserted after 0x5555 poweroff");
    $display("PASS SW+WDT warm reboot end-to-end: pulse=%0d cycles, DDR preserved, poweroff=1",
             warm_pulse_cycles);
    $finish;
  end

  initial begin
    repeat (30_000_000) @(posedge clk);
    $fatal(1, "warm reboot watchdog timeout");
  end
endmodule
