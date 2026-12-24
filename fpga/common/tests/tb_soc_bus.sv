`timescale 1ns / 1ps
`include "ddr_model.svh"

module tb_soc_bus #(
    parameter int WriteOutstanding = 4
);
  localparam int X = `RAPT_XLEN;
  localparam int Bytes = X / 8;
  localparam int Size = $clog2(Bytes);
  logic clk = 0, reset = 1, cold_reset = 1;
  wire sw_reset_req, sw_poweroff;
  always #5 clk = ~clk;
  axi4_if #(
      .XLEN(X),
      .DataW(X)
  ) dma_blitter ();
  axi4_if #(
      .XLEN(X),
      .DataW(X)
  ) dma_vblk ();
  axi4_if #(
      .XLEN(X),
      .DataW(X)
  ) cpu ();
  axi4_if #(
      .XLEN(X),
      .DataW(X)
  ) dma ();
  axi4_if #(
      .XLEN(X),
      .DataW(X)
  ) ddr ();
  logic blitter_irq, vblk_irq;
  rapt_axi4_dma_arb #(
      .XLEN(X)
  ) local_dma (
      .clk,
      .reset,
      .m0(dma_vblk),
      .m1(dma_blitter),
      .out(dma)
  );
  wire peripheral_rd, peripheral_wr;
  wire [15:0] peripheral_raddr, peripheral_waddr;
  wire [31:0] peripheral_wdata;
  wire [3:0] peripheral_wstrb;
  logic [31:0] peripheral_rdata, peripheral_mem[2];
  int peripheral_reads = 0, peripheral_writes = 0;
  always_ff @(posedge clk) begin
    if (peripheral_rd) begin
      peripheral_rdata <= peripheral_mem[peripheral_raddr[2]];
      peripheral_reads <= peripheral_reads + 1;
    end
    if (peripheral_wr) begin
      for (int b = 0; b < 4; b++)
      if (peripheral_wstrb[b])
        peripheral_mem[peripheral_waddr[2]][b*8+:8] <= peripheral_wdata[b*8+:8];
      peripheral_writes <= peripheral_writes + 1;
    end
  end
  rapt_soc_bus #(
      .XLEN(X),
      .WithDdr(`FPGA_DDR),
      .WriteOutstanding(WriteOutstanding),
      .WithPeripheral(1),
      .WithRtc(0),
      .With2dBlitter(`FPGA_2D_BLITTER),
      .WithLocalVirtioBlk(`FPGA_LOCAL_VIRTIO_BLK),
      .VblkBackingBase(64'h8000_8000),
      .VblkCapacitySectors(64'd8),
      .VblkReadOnly(1'b1),
      .CoherentDma(0),
      .RomFile("")
  ) dut (
      .clk,
      .reset,
      .cold_reset_i(cold_reset),
      .quiesce_req_i(1'b0),
      .reset_cause_i(32'h0002_0103),
      .uart_rx(1'b1),
      .uart_tx(),
      .uart_irq(),
      .rtc_irq(),
      .blitter_irq_o(blitter_irq),
      .vblk_irq_o(vblk_irq),
      .dma_blitter,
      .dma_vblk,
      .sw_reset_req_o(sw_reset_req),
      .sw_poweroff_o(sw_poweroff),
      .peripheral_rd,
      .peripheral_wr,
      .peripheral_raddr,
      .peripheral_waddr,
      .peripheral_wdata,
      .peripheral_wstrb,
      .peripheral_rdata,
      .vnet_req_valid_o(),
      .vnet_req_write_o(),
      .vnet_req_addr_o(),
      .vnet_req_size_o(),
      .vnet_req_wdata_o(),
      .vnet_req_wstrb_o(),
      .vnet_resp_valid_i(1'b1),
      .vnet_resp_rdata_i(64'd0),
      .vnet_resp_err_i(1'b1),
      .bridge_req_valid_o(),
      .bridge_req_write_o(),
      .bridge_req_addr_o(),
      .bridge_req_size_o(),
      .bridge_req_wdata_o(),
      .bridge_req_wstrb_o(),
      .bridge_resp_valid_i(1'b1),
      .bridge_resp_rdata_i(64'd0),
      .bridge_resp_err_i(1'b1),
      .external_write_valid_o(),
      .external_write_pending_o(),
      .external_write_first_o(),
      .external_write_last_o(),
      .idle_o(),
      .io_mmio_i('0),
      .io_mmio_o(),
      .cpu,
      .dma,
      .ddr
  );
  ddr_model #(
      .XLEN(X),
      .InjectErrors(1),
      .WriteOutstanding(2 * WriteOutstanding)
  ) memory (
      .clk,
      .reset,
      .axi(ddr)
  );

  task automatic aw(input logic [X-1:0] addr, input int len, input int size, input int burst,
                    input logic [3:0] id);
    @(negedge clk);
    cpu.awaddr = addr;
    cpu.awlen = 8'(len);
    cpu.awsize = 3'(size);
    cpu.awburst = 2'(burst);
    cpu.awid = id;
    cpu.awvalid = 1;
    do @(posedge clk); while (!cpu.awready);
    @(negedge clk);
    cpu.awvalid = 0;
  endtask

  task automatic w(input logic [X-1:0] data, input logic last, input logic [Bytes-1:0] mask);
    @(negedge clk);
    cpu.wdata = data;
    cpu.wstrb = mask;
    cpu.wlast = last;
    cpu.wvalid = 1;
    do @(posedge clk); while (!cpu.wready);
    @(negedge clk);
    cpu.wvalid = 0;
  endtask

  task automatic b(input logic [1:0] response, input logic [3:0] id);
    wait (cpu.bvalid);
    repeat (4) begin
      @(negedge clk);
      if (!cpu.bvalid || cpu.bid != id || cpu.bresp != response)
        $fatal(
            1, "B response/stall mismatch: id=%h resp=%h expected=%h", cpu.bid, cpu.bresp, response
        );
    end
    cpu.bready = 1;
    @(negedge clk);
    cpu.bready = 0;
  endtask

  task automatic ar(input logic [X-1:0] addr, input int len, input int size, input int burst);
    @(negedge clk);
    cpu.araddr = addr;
    cpu.arlen = 8'(len);
    cpu.arsize = 3'(size);
    cpu.arburst = 2'(burst);
    cpu.arid = 6;
    cpu.arvalid = 1;
    do @(posedge clk); while (!cpu.arready);
    @(negedge clk);
    cpu.arvalid = 0;
  endtask

  task automatic r(input logic [X-1:0] expected, input logic last, input logic [1:0] response,
                   input logic [X-1:0] mask);
    wait (cpu.rvalid);
    repeat (3) begin
      @(negedge clk);
      if (!cpu.rvalid || cpu.rid != 6 || cpu.rlast != last || cpu.rresp != response ||
          (cpu.rdata & mask) != (expected & mask))
        $fatal(
            1,
            "R response/stall mismatch: data=%h expected=%h id=%h last=%b resp=%h",
            cpu.rdata,
            expected,
            cpu.rid,
            cpu.rlast,
            cpu.rresp
        );
    end
    cpu.rready = 1;
    @(negedge clk);
    cpu.rready = 0;
  endtask

  task automatic device_write(input logic [31:0] addr, input logic [31:0] data,
                              input logic [1:0] response);
    aw(X'(addr), 0, 2, 1, 9);
    w(X'(data) << (8 * (addr % Bytes)), 1, Bytes'(15) << (addr % Bytes));
    b(response, 9);
  endtask

  task automatic device_read(input logic [31:0] addr, input logic [31:0] expected,
                             input logic [1:0] response);
    ar(X'(addr), 0, 2, 1);
    r(X'(expected) << (8 * (addr % Bytes)), 1, response, '1);
  endtask

  initial begin
    cpu.awvalid = 0;
    cpu.wvalid = 0;
    cpu.bready = 0;
    cpu.arvalid = 0;
    cpu.rready = 0;
    cpu.awcache = 0;
    cpu.arcache = 0;
    repeat (5) @(negedge clk);
    cold_reset = 0;
    reset = 0;

    // Exercise native AXI MMIO, including the high word lane and inactive windows.
    if (`FPGA_2D_BLITTER) begin
      device_read(32'h1000_b000, 32'h5242_4c54, 0);
      device_read(32'h1000_bffc, 0, 0);
      device_read(32'h1000_b002, 0, 3);
      // A NOP descriptor still fetches a whole line over the legacy DMA path.
      aw(X'(32'h8000_4000), 64 / Bytes - 1, Size, 1, 9);
      for (int i = 0; i < 64 / Bytes; i++) w(0, i == 64 / Bytes - 1, '1);
      b(0, 9);
      device_write(32'h1000_b018, 32'h8000_4000, 0);
      device_write(32'h1000_b020, 1, 0);
      device_write(32'h1000_b00c, 3, 0);
      device_write(32'h1000_b028, 1, 0);
      wait (blitter_irq);
      device_read(32'h1000_b024, 1, 0);
      device_write(32'h1000_b014, 2, 0);
    end else begin
      device_read(32'h1000_b000, 0, 3);
      device_write(32'h1000_bffc, 1, 3);
    end
    if (`FPGA_LOCAL_VIRTIO_BLK) begin
      device_read(32'h1000_c000, 32'h7472_6976, 0);
      device_read(32'h1000_c008, 2, 0);
      device_read(32'h1000_c010, 32'h266, 0);
      device_read(32'h1000_c100, 8, 0);
      device_read(32'h1000_cffc, 0, 0);
      device_write(32'h1000_c014, 1, 0);
      device_read(32'h1000_c010, 3, 0);
    end else begin
      device_read(32'h1000_c000, 0, 3);
      device_write(32'h1000_cffc, 1, 3);
    end
    if (blitter_irq || vblk_irq) $fatal(1, "unexpected local DMA interrupt");
    device_read(32'h1000_d000, 0, 3);
`ifdef FPGA_VECTOR_DEVICE_TEST
    // The failed operation must have no side effect, and stalled R/B replies
    // must not repeat a successful operation. Control reads are side-effect-free.
    device_write(32'h10000080, 32'h302, 0);
    device_read(32'h10000040, 32'h41410000, 0);
    device_read(32'h10000048, 32'h41410002, 2);
    device_read(32'h10000048, 32'h41410002, 0);
    device_write(32'h10000048, 32'h41410002, 2);
    device_write(32'h10000048, 32'h41410002, 0);
    device_read(32'h10000084, 32'h00040005, 0);
    device_read(32'h10000088, 32'h02010201, 0);
    device_read(32'h1000008c, 32'h41410002, 0);
    device_read(32'h10000090, 32'h00010002, 0);
    device_read(32'h10000094, 32'h00020003, 0);
    ar(X'(32'h10000040), 0, 0, 1);
    r(0, 1, 3, '1);
    device_write(32'h10000080, 32'h320, 0);
    device_read(32'h10000040, 32'h41410000, 0);
    device_read(32'h10000040, 32'h41410100, 0);
    device_read(32'h10000040, 32'h41410200, 2);
    device_read(32'h10000040, 32'h41410200, 0);
    device_read(32'h10000040, 32'h41410300, 0);
    device_write(32'h10000040, 32'h41410000, 0);
    device_write(32'h10000040, 32'h41410100, 0);
    device_write(32'h10000040, 32'h41410200, 2);
    device_write(32'h10000040, 32'h41410200, 0);
    device_write(32'h10000040, 32'h41410300, 0);
    device_read(32'h10000084, 32'h00010001, 0);
    device_read(32'h10000088, 32'h05040504, 0);
    device_read(32'h1000008c, 32'h41410300, 0);
    device_read(32'h10000090, 32'h00040004, 0);
    device_read(32'h10000094, 32'h00050005, 0);
    $display("PASS native vector side-effect device");
`endif
    // The board's whole MMIO window must be mapped and uncached by the CPU,
    // including packet SRAM, not just by this downstream AXI decoder.
    for (int offset = 0; offset < 65536; offset += 4) begin
      if (!rapt_pkg::pma_has_attr(
              32'h18000000 + 32'(offset), rapt_pkg::PmaMapped, 1'b1
          ) || !rapt_pkg::pma_has_attr(
              32'h18000000 + 32'(offset), rapt_pkg::PmaWritable, 1'b1
          ) || rapt_pkg::pma_has_attr(
              32'h18000000 + 32'(offset), rapt_pkg::PmaCacheable, 1'b1
          ))
        $fatal(1, "native peripheral is outside CPU uncached writable PMA");
    end
    // A synchronous 32-bit peripheral must preserve both RV64 lanes and
    // perform each side effect exactly once while AXI responses are stalled.
    for (int i = 0; i < 2; i++) begin
      aw(X'('h18000000 + 4 * i), 0, 2, 1, 9);
      w(X'(32'h12345678 + i) << (8 * ((4 * i) % Bytes)), 1, Bytes'(15) << ((4 * i) % Bytes));
      b(0, 9);
      ar(X'('h18000000 + 4 * i), 0, 2, 1);
      r(X'(32'h12345678 + i) << (8 * ((4 * i) % Bytes)), 1, 0, '1);
    end
    aw('h18000004, 0, 2, 1, 9);
    w(X'(32'haabbccdd) << (8 * (4 % Bytes)), 1, Bytes'(5) << (4 % Bytes));
    b(0, 9);
    ar('h18000004, 0, 2, 1);
    r(X'(32'h12bb56dd) << (8 * (4 % Bytes)), 1, 0, '1);
    // Reject byte, unaligned, and burst access without peripheral side effects.
    ar('h18000000, 0, 0, 1);
    r(0, 1, 3, '1);
    ar('h18000002, 0, 2, 1);
    r(0, 1, 3, '1);
    ar('h18000000, 1, 2, 1);
    r(0, 0, 3, '1);
    r(0, 1, 3, '1);
    aw('h18000002, 0, 2, 1, 9);
    w('1, 1, '1);
    b(3, 9);
    aw('h18000000, 1, 2, 1, 9);
    w('1, 0, '1);
    w('1, 1, '1);
    b(3, 9);
    if (peripheral_reads != 3 || peripheral_writes != 3)
      $fatal(1, "peripheral side effects repeated or invalid access accepted");
    // W can precede AW; the slave must backpressure without losing it.
    cpu.wvalid = 1;
    cpu.wdata = X'('h12345678);
    cpu.wstrb = '1;
    cpu.wlast = 1;
    repeat (3) begin
      @(negedge clk);
      if (cpu.wready) $fatal(1, "accepted W before AW");
    end
    aw(X'('h80000000), 0, Size, 1, 9);
    do @(posedge clk); while (!cpu.wready);
    @(negedge clk);
    cpu.wvalid = 0;
    b(0, 9);
    ar(X'('h80000000), 0, Size, 1);
    r(X'('h12345678), 1, 0, '1);

    aw(X'('h80000100), 3, Size, 1, 9);
    for (int i = 0; i < 4; i++) w(X'(64'h1234567887650000 + i), i == 3, '1);
    b(0, 9);
    ar(X'('h80000100), 3, Size, 1);
    for (int i = 0; i < 4; i++) r(X'(64'h1234567887650000 + i), i == 3, 0, '1);
    // Byte stores in every lane must preserve neighboring bytes.
    aw(X'('h80000200), 0, Size, 1, 9);
    w(0, 1, '1);
    b(0, 9);
    for (int i = 0; i < Bytes; i++) begin
      aw(X'('h80000200 + i), 0, 0, 1, 9);
      w(X'(8'h80 + i) << (i * 8), 1, Bytes'(1) << i);
      b(0, 9);
      ar(X'('h80000200 + i), 0, 0, 1);
      r(X'(8'h80 + i) << (i * 8), 1, 0, X'(255) << (i * 8));
    end
    // Read and write channels progress independently.
    fork
      begin
        aw('h0f000000, 0, Size, 1, 9);
        w(X'('hfeedcafe), 1, '1);
        b(0, 9);
      end
      begin
        ar(X'('h80000100), 3, Size, 1);
        for (int i = 0; i < 4; i++) r(X'(64'h1234567887650000 + i), i == 3, 0, '1);
      end
    join
    ar('h0f000000, 0, Size, 1);
    r(X'('hfeedcafe), 1, 0, '1);
    aw('h20000000, 0, Size, 1, 9);
    w('1, 1, '1);
    b(2, 9);
    ar('h20000000, 0, Size, 1);
    r(0, 1, 0, '1);
    aw('h40000000, 2, Size, 1, 9);
    for (int i = 0; i < 3; i++) w('1, i == 2, '1);
    b(3, 9);
    ar('h40000000, 2, Size, 1);
    for (int i = 0; i < 3; i++) r(0, i == 2, 3, '1);
    ar(X'('h80000ffc), 1, 2, 1);
    r(0, 0, 3, '1);
    r(0, 1, 3, '1);
    ar(X'('h80000001), 0, Size, 1);
    r(X'('h12345678), 1, 0, ~X'(255));
    ar(X'('h80000101), 3, Size, 1);
    for (int i = 0; i < 4; i++) r(X'(64'h1234567887650000 + i), i == 3, 0, '1);
    aw(X'('h80000201), 1, Size, 1, 9);
    w('1, 0, ~Bytes'(1));
    w(X'('habcd), 1, '1);
    b(0, 9);
    ar(X'('h80000200), 1, Size, 1);
    r((~X'(255)) | X'('h80), 0, 0, '1);
    r(X'('habcd), 1, 0, '1);
    aw('h0f000100, 1, Size, 0, 9);
    w(X'('habcd), 0, '1);
    w(X'('h1234), 1, '1);
    b(0, 9);
    ar('h0f000100, 1, Size, 0);
    r(X'('h1234), 0, 0, '1);
    r(X'('h1234), 1, 0, '1);
    ar(X'('h80000000), 0, Size + 1, 1);
    r(0, 1, 3, '1);
    ar(X'('h80000000), 0, Size, 2);
    r(0, 1, 3, '1);
    if (X == 64) begin
      ar(X'(64'h180000000), 0, Size, 1);
      r(0, 1, 3, '1);
    end
    // UART scratch register occupies its correct AXI byte lane.
    aw('h10000007, 0, 0, 1, 9);
    w(X'(8'h5a) << (8 * (7 % Bytes)), 1, Bytes'(1) << (7 % Bytes));
    b(0, 9);
    ar('h10000007, 0, 0, 1);
    r(X'(8'h5a) << (8 * (7 % Bytes)), 1, 0, '1);
    if (`FPGA_DDR) begin
      aw(X'('h80010000), 0, Size, 1, 9);
      w('1, 1, '1);
      b(2, 9);
      ar(X'('h80010000), 0, Size, 1);
      r('1, 1, 2, '1);
    end
    if (`FPGA_DDR) begin
      // Exercise full/empty transitions and pointer wrap at any configured depth.
      for (int round = 0; round < 3; round++) begin
        for (int n = 0; n < WriteOutstanding; n++) begin
          aw(X'('h80000b00 + n * Bytes), 0, Size, 1, 4'(n));
          w(X'(round * 256 + n), 1, '1);
        end
        @(negedge clk);
        cpu.awaddr = X'('h80000c00);
        cpu.awid = 14;
        cpu.awvalid = 1;
        repeat (6) begin
          @(negedge clk);
          if (cpu.awready) $fatal(1, "write queue accepted past its configured depth");
        end
        // Keep AWVALID asserted until a retiring response frees a slot.
        fork
          begin
            do @(posedge clk); while (!cpu.awready);
            @(negedge clk);
            cpu.awvalid = 0;
            w(X'(round * 256 + 128), 1, '1);
          end
          begin
            for (int n = 0; n < WriteOutstanding; n++) b(0, 4'(n));
            b(0, 14);
          end
        join
        ar(X'('h80000c00), 0, Size, 1);
        r(X'(round * 256 + 128), 1, 0, '1);
      end
      if (WriteOutstanding > 1) begin
        // Reserving a new slot and retiring the head on the same edge must
        // leave exactly one outstanding response with the replacement ID.
        aw(X'('h80000b80), 0, Size, 1, 6);
        w(X'('h12345678), 1, '1);
        wait (cpu.bvalid);
        @(negedge clk);
        if (cpu.bid != 6 || cpu.bresp != 0) $fatal(1, "turnover head response mismatch");
        cpu.awaddr = X'('h80000b90);
        cpu.awid = 7;
        cpu.awvalid = 1;
        cpu.bready = 1;
        @(posedge clk);
        if (!cpu.awready || !cpu.bvalid) $fatal(1, "write queue did not turn over concurrently");
        @(negedge clk);
        cpu.awvalid = 0;
        cpu.bready = 0;
        w(X'('h87654321), 1, '1);
        b(0, 7);
        ar(X'('h80000b90), 0, Size, 1);
        r(X'('h87654321), 1, 0, '1);
      end
    end
    if (`FPGA_DDR && WriteOutstanding == 4) begin
      // Fill all response slots before accepting any B. IDs and both DDR error
      // codes must survive queuing; a successful neighbor must remain successful.
      aw(X'('h80000400), 0, Size, 1, 1);
      w(X'('h11112222), 1, '1);
      aw(X'('h80010000), 0, Size, 1, 7);
      w(X'('h33334444), 1, '1);
      aw(X'('h80030000), 0, Size, 1, 2);
      w(X'('h55556666), 1, '1);
      aw(X'('h80000500), 0, Size, 1, 13);
      w(X'('h77778888), 1, '1);
      // Independent read traffic must progress despite stalled write responses.
      ar(X'('h80000100), 0, Size, 1);
      r(X'(64'h1234567887650000), 1, 0, '1);
      // A read overlapping the last pending write remains blocked until its B.
      fork
        begin
          ar(X'('h80000500), 0, Size, 1);
          r(X'('h77778888), 1, 0, '1);
        end
        begin
          repeat (6) begin
            @(posedge clk);
            if (cpu.arvalid && cpu.arready)
              $fatal(1, "read bypassed an outstanding overlapping write");
          end
          b(0, 1);
          b(2, 7);
          b(3, 2);
          repeat (6) begin
            @(posedge clk);
            if (cpu.arvalid && cpu.arready)
              $fatal(1, "read released before the matching write response");
          end
          b(0, 13);
        end
      join
      // The tail of a burst is covered by the hazard range, including bytes in
      // later beats. Missing WLAST is a local SLVERR on exactly that transaction.
      aw(X'('h80000700), 1, Size, 1, 3);
      w(X'('habcdef01), 0, '1);
      w(X'('h23456789), 0, '1);
      aw(X'('h80000800), 0, Size, 1, 12);
      w(X'('h13579bdf), 1, '1);
      fork
        begin
          ar(X'('h80000700 + Bytes), 0, Size, 1);
          r(X'('h23456789), 1, 0, '1);
        end
        begin
          repeat (6) begin
            @(posedge clk);
            if (cpu.arvalid && cpu.arready) $fatal(1, "read bypassed pending burst tail");
          end
          b(2, 3);
          b(0, 12);
        end
      join
      // MMIO side effects wait for every older DDR response, including errors.
      aw(X'('h80000900), 0, Size, 1, 5);
      w(X'('h2468ace0), 1, '1);
      fork
        begin
          aw(X'('h18000000), 0, 2, 1, 9);
          w(X'('hdeadbeef), 1, Bytes'(15));
          b(0, 9);
        end
        begin
          repeat (6) begin
            @(posedge clk);
            if ((cpu.awvalid && cpu.awready) || peripheral_writes != 3)
              $fatal(1, "MMIO write bypassed pending DDR write");
          end
          b(0, 5);
        end
      join
      if (peripheral_writes != 4) $fatal(1, "ordered MMIO write was lost or repeated");
      aw(X'('h80000a00), 0, Size, 1, 8);
      w(X'('h98765432), 1, '1);
      fork
        begin
          ar(X'('h18000000), 0, 2, 1);
          r(X'('hdeadbeef), 1, 0, '1);
        end
        begin
          repeat (6) begin
            @(posedge clk);
            if ((cpu.arvalid && cpu.arready) || peripheral_reads != 3)
              $fatal(1, "MMIO read bypassed pending DDR write");
          end
          b(0, 8);
        end
      join
      if (peripheral_reads != 4) $fatal(1, "ordered MMIO read was lost or repeated");
    end
    if (`FPGA_DDR) begin
      // Simultaneous conflicting requests give the write priority.
      aw(X'('h80000e00), 0, Size, 1, 9);
      w(0, 1, '1);
      b(0, 9);
      fork
        begin
          aw(X'('h80000e00), 0, Size, 1, 9);
          w(X'('h50607080), 1, '1);
          b(0, 9);
        end
        begin
          ar(X'('h80000e00), 0, Size, 1);
          r(X'('h50607080), 1, 0, '1);
        end
      join
      // A write cannot overtake an accepted read of the same address.
      ar(X'('h80000100), 0, Size, 1);
      wait (cpu.rvalid);
      fork
        begin
          aw(X'('h80000100), 0, Size, 1, 9);
          w(X'('h10203040), 1, '1);
          b(0, 9);
        end
        begin
          repeat (6) begin
            @(posedge clk);
            if (cpu.awvalid && cpu.awready) $fatal(1, "write overtook an older overlapping read");
          end
          r(X'(64'h1234567887650000), 1, 0, '1);
        end
      join
      // Normalize early WLAST for DDR while preserving the local error. A
      // downstream DECERR takes precedence when the framing is also malformed.
      aw(X'('h80000f00), 1, Size, 1, 9);
      w(X'('h5555aaaa), 1, '1);
      w(X'('haaaa5555), 1, '1);
      b(2, 9);
      aw(X'('h80030000), 0, Size, 1, 9);
      w('1, 0, '1);
      b(3, 9);
      // Reset drops outstanding response metadata as well as the active burst.
      aw(X'('h80000d00), 0, Size, 1, 10);
      w(X'('hbad0bad0), 1, '1);
      @(negedge clk);
      reset = 1;
      repeat (3) @(negedge clk);
      reset = 0;
      repeat (35) begin
        @(negedge clk);
        if (cpu.bvalid) $fatal(1, "pre-reset DDR response survived reset");
      end
      aw(X'('h80000d00), 0, Size, 1, 11);
      w(X'('h12344321), 1, '1);
      b(0, 11);
      ar(X'('h80000d00), 0, Size, 1);
      r(X'('h12344321), 1, 0, '1);

      // Multi-outstanding DDR4 burst reads (MLP >= 5) + trailing MMIO ordering.
      begin
        int prev_periph_reads;
        int beat_idx[16];
        int beats_done;
        for (int k = 0; k < 5; k++) begin
          aw(X'('h80002000 + k * 64), 3, Size, 1, 4'(k + 1));
          for (int b_i = 0; b_i < 4; b_i++)
          w(X'(64'hace0_0000_0000_0000 + k * 256 + b_i), b_i == 3, '1);
          b(0, 4'(k + 1));
        end
        for (int i = 0; i < 16; i++) beat_idx[i] = 0;
        prev_periph_reads = peripheral_reads;
        cpu.rready = 0;
        for (int k = 0; k < 5; k++) begin
          @(negedge clk);
          cpu.araddr = X'('h80002000 + k * 64);
          cpu.arlen = 8'd3;
          cpu.arsize = 3'(Size);
          cpu.arburst = 2'd1;
          cpu.arid = 4'(k + 1);
          cpu.arvalid = 1'b1;
          do @(posedge clk); while (!cpu.arready);
          @(negedge clk);
          cpu.arvalid = 1'b0;
        end
        // Issue a trailing peripheral MMIO read while 5 DDR4 bursts are in flight.
        @(negedge clk);
        cpu.araddr = X'('h18000000);
        cpu.arlen = 8'd0;
        cpu.arsize = 3'd2;
        cpu.arburst = 2'd1;
        cpu.arid = 4'd6;
        cpu.arvalid = 1'b1;
        do @(posedge clk); while (!cpu.arready);
        @(negedge clk);
        cpu.arvalid = 1'b0;
        repeat (4) @(posedge clk);
        if (dut.ddr_rd_count < 4)
          $fatal(1, "expected >=4 overlapping DDR4 reads, got %0d", dut.ddr_rd_count);
        if (peripheral_reads != prev_periph_reads)
          $fatal(1, "trailing MMIO read fired before in-flight DDR4 bursts drained");
        @(negedge clk);
        cpu.rready = 1'b1;
        beats_done = 0;
        while (beats_done < 21) begin
          @(posedge clk);
          if (cpu.rvalid && cpu.rready) begin
            int id_i;
            id_i = int'(cpu.rid);
            if (id_i >= 1 && id_i <= 5) begin
              logic [X-1:0] exp_w;
              exp_w = X'(64'hace0_0000_0000_0000 + (64'(id_i) - 1) * 256 + beat_idx[id_i]);
              if (cpu.rresp != 2'b00 || cpu.rdata != exp_w || cpu.rlast != (beat_idx[id_i] == 3))
                $fatal(
                    1,
                    "MLP DDR4 R mismatch id=%0d beat=%0d got=%h exp=%h last=%b",
                    id_i,
                    beat_idx[id_i],
                    cpu.rdata,
                    exp_w,
                    cpu.rlast
                );
              beat_idx[id_i] = beat_idx[id_i] + 1;
            end else if (id_i == 6) begin
              if (beats_done != 20 || !cpu.rlast || cpu.rresp != 2'b00)
                $fatal(1, "trailing MMIO R arrived out of order at beat %0d", beats_done);
            end else begin
              $fatal(1, "unexpected RID %0d during MLP test", id_i);
            end
            beats_done = beats_done + 1;
          end
        end
        @(negedge clk);
        cpu.rready = 1'b0;
        if (peripheral_reads != prev_periph_reads + 1)
          $fatal(1, "trailing MMIO read count mismatch after MLP drain");
      end
    end
    // Reset abandons local in-flight replies, and a new request can complete.
    ar(X'('h0f000000), 0, Size, 1);
    wait (cpu.rvalid);
    @(negedge clk);
    reset = 1;
    repeat (3) @(negedge clk);
    reset = 0;
    ar(X'('h0f000000), 0, Size, 1);
    r(X'('hfeedcafe), 1, 0, '1);
    // SiFive Test Finisher (0x0010_0000): poweroff, warm reset quiesce, and
    // sticky status/counter across warm reset vs cold_reset.
    ar(X'('h00100000), 0, 2, 1);
    r(X'(0), 1, 0, '1);
    ar(X'('h00100004), 0, 2, 1);
    r(X'(0), 1, 0, '1);
    if (sw_reset_req || sw_poweroff) $fatal(1, "finisher outputs non-zero after cold reset");
    // Unaligned / non-32-bit finisher access must return DECERR.
    ar(X'('h00100002), 0, 1, 1);
    r(X'(0), 1, 3, '1);
    // Write 0x5555 (SHUTDOWN / PASS): latches sw_poweroff without sw_reset_req.
    aw(X'('h00100000), 0, 2, 1, 9);
    w(X'('h00005555), 1, Bytes'(15));
    b(0, 9);
    if (!sw_poweroff || sw_reset_req) $fatal(1, "finisher 0x5555 did not latch sw_poweroff");
    ar(X'('h00100000), 0, 2, 1);
    r(X'('h00005555), 1, 0, '1);
    // Write 0x7777 (REBOOT): completes B response, arms sw_reset_req, and
    // blocks new CPU requests so DDR4 stays quiescent until warm reset.
    aw(X'('h00100000), 0, 2, 1, 9);
    w(X'('h00007777), 1, Bytes'(15));
    b(0, 9);
    if (!sw_reset_req) $fatal(1, "finisher 0x7777 did not assert sw_reset_req");
    @(negedge clk);
    if (cpu.arready || cpu.awready)
      $fatal(1, "bus accepted new CPU requests after finisher 0x7777 quiesce");
    if (!dut.idle_o) $fatal(1, "bus did not reach idle_o after finisher 0x7777 B response");
    // Warm reset clears sw_reset_req/sw_poweroff but preserves sticky status & count.
    reset = 1;
    repeat (3) @(negedge clk);
    reset = 0;
    if (sw_reset_req || sw_poweroff) $fatal(1, "warm reset failed to clear finisher flags");
    ar(X'('h00100000), 0, 2, 1);
    r(X'('h00007777), 1, 0, '1);
    ar(X'('h00100004), 0, 2, 1);
    r(X'(1) << (8 * (4 % Bytes)), 1, 0, '1);
    ar(X'('h00100008), 0, 2, 1);
    r(X'('h00020103), 1, 0, '1);
    // Cold reset clears sticky finisher status & warm reset counter.
    @(negedge clk);
    cold_reset = 1;
    reset = 1;
    repeat (3) @(negedge clk);
    cold_reset = 0;
    reset = 0;
    ar(X'('h00100000), 0, 2, 1);
    r(X'(0), 1, 0, '1);
    ar(X'('h00100004), 0, 2, 1);
    r(X'(0), 1, 0, '1);
    $display("PASS native bus RV%0d DDR=%0d writes=%0d", X, `FPGA_DDR, WriteOutstanding);
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "native bus watchdog");
  end
endmodule
