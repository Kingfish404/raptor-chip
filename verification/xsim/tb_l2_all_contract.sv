`include "rapt.svh"
`include "rapt_soc_if.svh"

// ---- tb_l2_adapter_write_allocate ----
module tb_l2_adapter_write_allocate;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int LineBeats = 1 << `RAPT_L2_LINE_LEN;
  localparam logic [XLEN-1:0] LineAddr = XLEN'('h80000200);
  localparam logic [XLEN-1:0] ZeroAddr = XLEN'('h80000240);
  localparam logic [XLEN-1:0] StoreData = XLEN'('h123456789abcdef0);
  localparam logic [XLEN-1:0] MergedWord = ((LineAddr + XLEN'(1)) & ~XLEN'('hff))
      | (StoreData & XLEN'('hff));

  logic clock = 1'b0;
  logic reset = 1'b1;
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) mem ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();

  rapt_axi_master #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) adapter (
      .clock,
      .reset,
      .mem,
      .axi(axi_s)
  ,
      .rd_req_cacheable(1'b0)
  );
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .axi_s,
      .axi_m
  ,
      .probe_ready_i(1'b1),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );

  always #5 clock = ~clock;
  `include "tb_common.svh"

  initial begin
    bit accepted;
    bit got_response;
    check(`RAPT_L2_N_WAYS == 8 && `RAPT_L2_LEN == 10,
          "adapter allocation test requires the BOOM L2 geometry");
`ifndef RAPT_L2_STORE_WRITEBACK
    fail("adapter allocation test requires bufferable L2 stores");
`endif
    mem.rd_req_valid = 1'b0;
    mem.rd_req_id = '0;
    mem.rd_req_addr = '0;
    mem.rd_req_size = 3'($clog2(XLEN / 8));
    mem.rd_req_len = 8'd0;
    mem.rd_req_burst = 2'b01;
    mem.rd_req_pbmt = 2'b00;
    mem.rd_req_noallocate = 1'b0;
    mem.rd_rsp_ready = 1'b1;
    mem.wr_req_valid = 1'b0;
    mem.wr_req_id = '0;
    mem.wr_req_addr = '0;
    mem.wr_req_size = 3'($clog2(XLEN / 8));
    mem.wr_req_data = '0;
    mem.wr_req_strb = '0;
    mem.wr_req_zero = 1'b0;
    mem.wr_req_pbmt = 2'b00;
    mem.wr_rsp_ready = 1'b1;
    axi_m.arready = 1'b0;
    axi_m.rid = '0;
    axi_m.rdata = '0;
    axi_m.rresp = 2'b00;
    axi_m.rlast = 1'b1;
    axi_m.rvalid = 1'b0;
    axi_m.awready = 1'b0;
    axi_m.wready = 1'b0;
    axi_m.bid = '0;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b0;
    tick(4);
    reset = 1'b0;
    for (int cycle = 0; cycle < (1 << `RAPT_L2_LEN) + 64 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "directory reset wipe timed out");

    mem.wr_req_valid = 1'b1;
    mem.wr_req_id = 4'h5;
    mem.wr_req_addr = LineAddr + XLEN'(XLEN / 8);
    mem.wr_req_data = StoreData;
    mem.wr_req_strb = (XLEN / 8)'(1);
    #1;
    check(mem.wr_req_ready, "adapter did not accept the cacheable store");
    tick(1);
    mem.wr_req_valid = 1'b0;
    #1;
    check(axi_s.awvalid && axi_s.awcache == 4'hf,
          "adapter stripped the L2 write-back cache attribute");
    accepted = 1'b0;
    for (int cycle = 0; cycle < 64 && !accepted; cycle++) begin
      check(!axi_m.awvalid && !mem.wr_rsp_valid, "store miss bypassed L2 allocation");
      if (axi_m.arvalid) begin
        check(axi_m.araddr == LineAddr && axi_m.arlen == 8'(LineBeats - 1) && axi_m.arid == 4'h5,
              "adapter store miss requested the wrong refill");
        axi_m.arready = 1'b1;
        tick(1);
        axi_m.arready = 1'b0;
        accepted = 1'b1;
      end else tick(1);
    end
    check(accepted, "adapter store miss did not request a refill");
    for (int beat = 0; beat < LineBeats; beat++) begin
      axi_m.rid = 4'h5;
      axi_m.rdata = LineAddr + XLEN'(beat);
      axi_m.rlast = beat == LineBeats - 1;
      axi_m.rvalid = 1'b1;
      check(!mem.wr_rsp_valid, "adapter store completed before line install");
      accepted = 1'b0;
      for (int cycle = 0; cycle < 64 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_m.rready;
      end
      check(accepted, "store miss did not accept refill data");
      #1;
      axi_m.rvalid = 1'b0;
    end
    got_response = 1'b0;
    for (int cycle = 0; cycle < 64 && !got_response; cycle++) begin
      if (mem.wr_rsp_valid) begin
        check(mem.wr_rsp_id == 4'h5 && !mem.wr_rsp_error,
              "allocated store returned the wrong adapter response");
        got_response = 1'b1;
      end else tick(1);
    end
    check(got_response && !axi_m.awvalid, "allocated store did not complete locally");
    tick(2);

    mem.rd_req_valid = 1'b1;
    mem.rd_req_id = 4'h3;
    mem.rd_req_addr = LineAddr + XLEN'(XLEN / 8);
    accepted = 1'b0;
    for (int cycle = 0; cycle < 64 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = mem.rd_req_ready;
    end
    check(accepted, "adapter read was not accepted after store allocation");
    #1;
    mem.rd_req_valid = 1'b0;
    got_response = 1'b0;
    for (int cycle = 0; cycle < 64 && !got_response; cycle++) begin
      check(!axi_m.arvalid, "allocated store line missed on the next read");
      if (mem.rd_rsp_valid) begin
        check(
            mem.rd_rsp_id == 4'h3 && mem.rd_rsp_data == MergedWord
                  && !mem.rd_rsp_error && mem.rd_rsp_last,
            "adapter read did not see the merged store byte");
        got_response = 1'b1;
      end else tick(1);
    end
    check(got_response, "adapter read after store allocation timed out");

    // The real adapter encodes ZERO as one aligned, full-strobe line burst.
    // BOOM's PutFullData policy must install it without an outer read or write.
    tick(2);
    mem.wr_req_valid = 1'b1;
    mem.wr_req_zero = 1'b1;
    mem.wr_req_id = 4'h6;
    mem.wr_req_addr = ZeroAddr + XLEN'(7);
    accepted = 1'b0;
    for (int cycle = 0; cycle < 64 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = mem.wr_req_ready;
    end
    check(accepted, "adapter ZERO request was not accepted");
    #1;
    mem.wr_req_valid = 1'b0;
    mem.wr_req_zero = 1'b0;
    got_response = 1'b0;
    for (int cycle = 0; cycle < 128 && !got_response; cycle++) begin
      check(!axi_m.arvalid && !axi_m.awvalid, "adapter ZERO unexpectedly accessed external memory");
      if (mem.wr_rsp_valid) begin
        check(mem.wr_rsp_id == 4'h6 && !mem.wr_rsp_error,
              "adapter ZERO returned the wrong local response");
        got_response = 1'b1;
      end else tick(1);
    end
    check(got_response, "adapter ZERO local completion timed out");
    tick(2);

    for (int word = 0; word < 2; word++) begin
      mem.rd_req_valid = 1'b1;
      mem.rd_req_id = 4'(word + 7);
      mem.rd_req_addr = ZeroAddr + XLEN'(word == 0 ? 0 : (LineBeats - 1) * (XLEN / 8));
      accepted = 1'b0;
      for (int cycle = 0; cycle < 64 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = mem.rd_req_ready;
      end
      check(accepted, "adapter ZERO line read was not accepted");
      #1;
      mem.rd_req_valid = 1'b0;
      got_response = 1'b0;
      for (int cycle = 0; cycle < 64 && !got_response; cycle++) begin
        check(!axi_m.arvalid && !axi_m.awvalid, "adapter ZERO line was not resident in L2");
        if (mem.rd_rsp_valid) begin
          check(
              mem.rd_rsp_id == 4'(word + 7) && mem.rd_rsp_data == '0
                    && !mem.rd_rsp_error && mem.rd_rsp_last,
              "adapter ZERO line returned nonzero data");
          got_response = 1'b1;
        end else tick(1);
      end
      check(got_response, "adapter ZERO line read timed out");
      tick(2);
    end
    $display("PASS: adapter store and ZERO allocate in BOOM L2 RV%0d", XLEN);
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "L2 adapter write allocation watchdog");
  end
endmodule

// ---- tb_l2_cross_line_put ----
module tb_l2_cross_line_put;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int LineBeats = 1 << `RAPT_L2_LINE_LEN;
  localparam logic [XLEN-1:0] LineAddr = XLEN'('h80000100);
  localparam logic [XLEN-1:0] BurstAddr = LineAddr + XLEN'((LineBeats - 1) * (XLEN / 8));
  localparam logic [XLEN-1:0] ErrorAddr = XLEN'('h80000300);
  localparam logic [XLEN-1:0] FullAddr = XLEN'('h80000400);
  localparam logic [XLEN-1:0] LongAddr = XLEN'('h80000600);
  logic clock = 0;
  logic reset = 1;
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i  (rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_ready_i(1'b1),
      .axi_s,
      .axi_m
  ,
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  task automatic send_burst_beat(input logic [XLEN-1:0] data, input bit last,
                                 input logic [XLEN/8-1:0] mask = '1);
    bit accepted;
    axi_s.wdata = data;
    axi_s.wstrb = mask;
    axi_s.wlast = last;
    axi_s.wvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.wready;
    end
    check(accepted, "cross-line W stalled");
    #1;
    axi_s.wvalid = 0;
  endtask

  task automatic read_resident(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] expected);
    axi_s.rready = 0;
    send_l2_ar(addr, 4'h3);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && !axi_m.arvalid && axi_s.rdata == expected && axi_s.rresp == 2'b00,
          $sformatf("cross-line readback at %h got %h expected %h", addr, axi_s.rdata, expected));
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;
  endtask

  initial begin
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    bit accepted;
    init_l2_axi(0);
    tick(5);
    reset = 0;
    for (int cycle = 0; cycle < 1200 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "directory wipe timed out");

    send_l2_ar(LineAddr, 4'h1);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr && outer_len == 8'(LineBeats - 1), "initial refill shape");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h100 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && dut.ms_busy; cycle++) tick(1);
    check(!dut.ms_busy, "initial refill did not retire");

    // A cacheable two-beat INCR crosses from a resident line into a miss.
    // It commits the first line, refills the second, and returns one B.
    axi_s.awaddr = BurstAddr;
    axi_s.awid = 4'h2;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'hf;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "cross-line INCR did not allocate locally");
    #1;
    axi_s.awvalid = 0;
    send_burst_beat(XLEN'('haa), 0);
    send_burst_beat(XLEN'('hbb), 1);
    check(!axi_m.awvalid && !axi_m.wvalid, "allocated cross-line Put was forwarded");
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr + XLEN'(64) && outer_len == 8'(LineBeats - 1),
          "second-line refill shape");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h200 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h2 && axi_s.bresp == 2'b00,
          "cross-line INCR did not return one local B");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    read_resident(BurstAddr, XLEN'('haa));
    read_resident(LineAddr + XLEN'(64), XLEN'('hbb));

    // An error in the second line does not roll back the already committed
    // first line, and the failed second line must remain uncached.
    axi_s.awaddr = LineAddr + XLEN'(64 + (LineBeats - 1) * (XLEN / 8));
    axi_s.awid = 4'ha;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "second-segment error Put did not allocate");
    #1;
    axi_s.awvalid = 0;
    send_burst_beat(XLEN'('hdd), 0);
    send_burst_beat(XLEN'('hee), 1);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr + XLEN'(128), "failed second-line refill address");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h400 + beat), beat == LineBeats - 1,
                           beat == LineBeats - 1 ? 2'b10 : 2'b00);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'ha && axi_s.bresp == 2'b10,
          "second-segment error response");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    read_resident(LineAddr + XLEN'(64 + (LineBeats - 1) * (XLEN / 8)), XLEN'('hdd));
    axi_s.rready = 1;
    send_l2_ar(LineAddr + XLEN'(128), 4'hb);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr + XLEN'(128), "failed second line was installed");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h400 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && dut.ms_busy; cycle++) tick(1);
    check(!dut.ms_busy, "post-error line refill did not retire");

    // Two byte writes straddle the boundary but touch different SRAM words.
    axi_s.awaddr = LineAddr + XLEN'(63);
    axi_s.awid = 4'h9;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'd0;
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "narrow cross-line Put did not allocate");
    #1;
    axi_s.awvalid = 0;
    send_burst_beat(XLEN'('h5a) << (8 * (XLEN / 8 - 1)), 0, (XLEN / 8)'(1 << (XLEN / 8 - 1)));
    send_burst_beat(XLEN'('h6b), 1, (XLEN / 8)'(1));
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(
        axi_s.bvalid && axi_s.bid == 4'h9 && axi_s.bresp == 2'b00
              && !axi_m.awvalid && !axi_m.arvalid,
        "narrow cross-line Put response");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    read_resident(BurstAddr, XLEN'('haa) | (XLEN'('h5a) << (8 * (XLEN / 8 - 1))));
    read_resident(LineAddr + XLEN'(64), XLEN'('h6b));

    // Two complete lines need neither old-data refill. The second segment
    // starts after the first line's SourceD beat writes and directory commit.
    axi_s.awaddr = FullAddr;
    axi_s.awid = 4'h7;
    axi_s.awlen = 8'(2 * LineBeats - 1);
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "two-line full Put did not allocate locally");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 2 * LineBeats; beat++)
    send_burst_beat(XLEN'('h500 + beat), beat == 2 * LineBeats - 1);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      check(!axi_m.awvalid && !axi_m.arvalid, "two-line full Put fetched old data");
      tick(1);
    end
    check(axi_s.bvalid && axi_s.bid == 4'h7 && axi_s.bresp == 2'b00, "two-line full Put response");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    read_resident(FullAddr, XLEN'('h500));
    read_resident(FullAddr + XLEN'((2 * LineBeats - 1) * (XLEN / 8)),
                  XLEN'('h500 + 2 * LineBeats - 1));

    // The 40-beat shared Put pool must make progress on a longer burst.
    axi_s.awaddr = LongAddr;
    axi_s.awid = 4'h8;
    axi_s.awlen = 8'd47;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "long Put did not allocate locally");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 48; beat++) send_burst_beat(XLEN'('h900 + beat), beat == 47);
    for (int cycle = 0; cycle < 256 && !axi_s.bvalid; cycle++) begin
      check(!axi_m.awvalid && !axi_m.arvalid, "long full Put fetched old data");
      tick(1);
    end
    check(axi_s.bvalid && axi_s.bid == 4'h8 && axi_s.bresp == 2'b00, "long Put response");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    read_resident(LongAddr, XLEN'('h900));
    read_resident(LongAddr + XLEN'(47 * (XLEN / 8)), XLEN'('h92f));

    if (XLEN == 64) begin
      // Sixteen 8-byte WRAP beats visit line A, line B, then line A again.
      axi_s.awaddr = BurstAddr;
      axi_s.awid = 4'h4;
      axi_s.awlen = 8'd15;
      axi_s.awsize = 3'($clog2(XLEN / 8));
      axi_s.awburst = 2'b10;
      axi_s.awvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.awready;
      end
      check(accepted && dut.burst_alloc_needs_read, "cross-line WRAP did not allocate locally");
      #1;
      axi_s.awvalid = 0;
      for (int beat = 0; beat < 16; beat++) send_burst_beat(XLEN'('h700 + beat), beat == 15);
      for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
        check(!axi_m.awvalid && !axi_m.arvalid, "resident WRAP reached outer memory");
        tick(1);
      end
      check(axi_s.bvalid && axi_s.bid == 4'h4 && axi_s.bresp == 2'b00, "cross-line WRAP response");
      axi_s.bready = 1;
      tick(1);
      axi_s.bready = 0;
      read_resident(BurstAddr, XLEN'('h700));
      read_resident(LineAddr + XLEN'(64), XLEN'('h701));
      read_resident(LineAddr, XLEN'('h709));
    end

    // A failed first segment must drain all remaining W beats before B.
    axi_s.awaddr = ErrorAddr + XLEN'((LineBeats - 1) * (XLEN / 8));
    axi_s.awid = 4'h5;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "failing cross-line Put did not allocate");
    #1;
    axi_s.awvalid = 0;
    send_burst_beat(XLEN'('hca), 0);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == ErrorAddr, "failing segment refill address");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h300 + beat), beat == LineBeats - 1,
                           beat == LineBeats - 1 ? 2'b10 : 2'b00);
    tick(3);
    check(!axi_s.bvalid, "B escaped before WLAST after segment failure");
    send_burst_beat(XLEN'('hcb), 1);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h5 && axi_s.bresp == 2'b10, "failed segment response");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    send_l2_ar(ErrorAddr + XLEN'((LineBeats - 1) * (XLEN / 8)), 4'h6);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == ErrorAddr, "failed segment left speculative line installed");
    $display("PASS: segmented cross-line INCR/WRAP Put and error drain XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l2_forwarded_client ----
// A forwarded cacheable write must revoke an L1D-owned resident line before
// reporting success; otherwise the client can keep reading its stale copy.
`include "rapt.svh"
`include "rapt_soc_if.svh"

module tb_l2_forwarded_client;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int LineBeats = 1 << `RAPT_L2_LINE_LEN;
  localparam int LineBytes = LineBeats * (XLEN / 8);
  localparam logic [XLEN-1:0] LineAddr = XLEN'('h80000100);
  localparam logic [XLEN-1:0] OtherLineAddr = LineAddr + XLEN'(LineBytes);
  localparam logic [XLEN-1:0] BoundaryAddr = OtherLineAddr - XLEN'(XLEN / 8);
  localparam logic [XLEN-1:0] NewWord = XLEN'('h12345678);
  localparam logic [XLEN-1:0] DirtyWord = XLEN'('hfedcba98);
  localparam logic [XLEN-1:0] FailedWord = XLEN'('hdeadbeef);

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic probe_valid;
  logic probe_ready = 1'b0;
  logic [XLEN-1:0] probe_addr;
  logic probe_release_valid = 1'b0;
  logic [XLEN-1:0] probe_release_addr, probe_release_data;
  logic probe_release_ready;
  logic release_valid = 1'b0;
  logic [XLEN-1:0] release_addr = '0;
  logic [XLEN-1:0] release_data = '0;
  logic release_has_data = 1'b0;
  logic release_mask = 1'b0;
  logic release_last = 1'b1;
  logic release_ready, release_ack;
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .probe_valid_o(probe_valid),
      .probe_addr_o(probe_addr),
      .probe_ready_i(probe_ready),
      .probe_release_valid_i(probe_release_valid),
      .probe_release_addr_i(probe_release_addr),
      .probe_release_data_i(probe_release_data),
      .probe_release_ready_o(probe_release_ready),
      .release_valid_i(release_valid),
      .release_addr_i(release_addr),
      .release_data_i(release_data),
      .release_has_data_i(release_has_data),
      .release_mask_i(release_mask),
      .release_last_i(release_last),
      .release_ready_o(release_ready),
      .release_ack_o(release_ack),
      .axi_s,
      .axi_m
  ,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .l1d_writeback_pending_i(1'b0)
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  initial begin
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr, outer_data;
    logic [XLEN/8-1:0] outer_strb;
    logic [7:0] outer_len;
    logic outer_last;
    bit probe_seen;
    bit outer_b_seen;
    init_l2_axi(0);
    probe_ready = 1'b0;
    release_last = 1'b1;
    tick(5);
    reset = 1'b0;
    for (int cycle = 0; cycle < 1200 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "directory wipe timed out");

    // AXI read ID 2 identifies the probe-capable L1D client.
    send_l2_ar(LineAddr, 4'h2);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr && outer_len == 8'(LineBeats - 1), "D-client refill shape");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h100 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && dut.ms_busy; cycle++) tick(1);
    check(!dut.ms_busy, "D-client refill did not retire");

    // AWCACHE[0]=0 forwards the write and waits for the outer B. The
    // cacheability bits remain set, so the resident L2 line must stay coherent.
    send_l2_aw(LineAddr, 4'h4, 4'he);
    send_l2_w_full(NewWord);
    check(
        dut.u_write_ctrl.wbuf[dut.d_rptr].lookup_hit
          && dut.u_write_ctrl.wbuf[dut.d_rptr].lookup_clients,
        "test did not reach a resident D-client-owned line");
    accept_l2_downstream_write(outer_id, outer_addr, outer_data, outer_strb, outer_last);
    check(
        outer_id == 4'h4 && outer_addr == LineAddr && outer_data == NewWord
          && &outer_strb && outer_last,
        "forwarded scalar outer write shape");

    axi_m.bid = outer_id;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    probe_seen = 1'b0;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !probe_seen; cycle++) begin
      check(!axi_s.bvalid, "forwarded write completed while L1D still owns the line");
      if (probe_valid) begin
        check(probe_addr == LineAddr, "forwarded write probed the wrong line");
        probe_seen = 1'b1;
      end else begin
        if (axi_m.bready) outer_b_seen = 1'b1;
        tick(1);
        if (outer_b_seen) axi_m.bvalid = 1'b0;
      end
    end
    check(probe_seen, "forwarded write did not probe its D-client owner");
    // The owner may have a newer dirty word elsewhere in the line. Its
    // ProbeAckData must reach the selected L2 way before the forwarded mask.
    probe_release_addr  = LineAddr + XLEN'(2 * (XLEN / 8));
    probe_release_data  = DirtyWord;
    probe_release_valid = 1'b1;
    for (int cycle = 0; cycle < 64 && !probe_release_ready; cycle++) tick(1);
    check(probe_release_ready, "forwarded ProbeAckData was not accepted");
    tick(1);
    probe_release_valid = 1'b0;
    repeat (3) begin
      check(!axi_s.bvalid, "forwarded B escaped before probe acknowledgment");
      tick(1);
    end
    probe_ready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) begin
        outer_b_seen = 1'b1;
        tick(1);
        axi_m.bvalid = 1'b0;
      end else tick(1);
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'h4 && axi_s.bresp == 2'b00,
          "forwarded write did not return a successful B after probe");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;

    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr + XLEN'(2 * (XLEN / 8)), 4'h1);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(!axi_m.arvalid && axi_s.rvalid && axi_s.rdata == DirtyWord,
          "forwarded write lost the D-client's unrelated dirty word");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;

    // Give the line back to the D client, then exercise the independent
    // forwarded-burst journal path with two beats in the same owned line.
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == NewWord, "D-client did not re-own updated line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready = 1'b0;

    axi_s.awaddr = LineAddr;
    axi_s.awid = 4'h5;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "forwarded client-owned burst AW stalled");
    tick(1);
    axi_s.awvalid = 1'b0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata  = NewWord + XLEN'(beat + 1);
      axi_s.wstrb  = '1;
      axi_s.wlast  = beat == 1;
      axi_s.wvalid = 1'b1;
      for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
      check(axi_s.wready, "forwarded client-owned burst W stalled");
      tick(1);
      axi_s.wvalid = 1'b0;
    end
    axi_m.awready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.awvalid; cycle++) tick(1);
    check(axi_m.awvalid && axi_m.awid == 4'h5 && axi_m.awaddr == LineAddr && axi_m.awlen == 8'd1,
          "forwarded client-owned outer AW shape");
    tick(1);
    axi_m.awready = 1'b0;
    axi_m.wready  = 1'b1;
    for (int beat = 0; beat < 2; beat++) begin
      for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
      check(axi_m.wvalid && axi_m.wdata == NewWord + XLEN'(beat + 1) && axi_m.wlast == (beat == 1),
            "forwarded client-owned outer W shape");
      tick(1);
    end
    axi_m.wready = 1'b0;
    axi_m.bid = 4'h5;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    probe_seen = 1'b0;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !probe_seen; cycle++) begin
      check(!axi_s.bvalid, "forwarded burst B escaped before D-client Probe");
      if (probe_valid) begin
        check(probe_addr == LineAddr, "forwarded burst probed the wrong line");
        probe_seen = 1'b1;
      end else begin
        if (axi_m.bready) outer_b_seen = 1'b1;
        tick(1);
        if (outer_b_seen) axi_m.bvalid = 1'b0;
      end
    end
    check(probe_seen, "forwarded burst did not probe its D-client owner");
    repeat (3) begin
      check(!axi_s.bvalid, "forwarded burst B escaped before Probe Ack");
      tick(1);
    end
    probe_ready = 1'b1;
    tick(1);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      check(!probe_valid, "forwarded burst reprobed the already revoked D-client line");
      if (axi_m.bready && axi_m.bvalid) begin
        outer_b_seen = 1'b1;
        tick(1);
        axi_m.bvalid = 1'b0;
      end else tick(1);
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'h5 && axi_s.bresp == 2'b00,
          "forwarded burst did not return B after Probe Ack");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;
    for (int beat = 0; beat < 2; beat++) begin
      send_l2_ar(LineAddr + XLEN'(beat * (XLEN / 8)), 4'h1);
      for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
      check(!axi_m.arvalid && axi_s.rvalid && axi_s.rdata == NewWord + XLEN'(beat + 1),
            "forwarded client-owned burst did not update its resident L2 data");
      check(!dut.dir_lookup_clients, "forwarded write retained stale D-client ownership");
      axi_s.rready = 1'b1;
      tick(1);
      axi_s.rready = 1'b0;
    end

    // A line change within the journal must request a new Probe. Re-own
    // the first line and fill the adjacent line through the D client.
    axi_s.rready = 1'b1;
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && (dut.rs != dut.R_IDLE || dut.rs_rvalid); cycle++) tick(1);
    check(dut.rs == dut.R_IDLE && !dut.rs_rvalid, "first line D-client reownership stalled");
    send_l2_ar(OtherLineAddr, 4'h2);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == OtherLineAddr && outer_len == 8'(LineBeats - 1),
          "second D-client refill shape");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h200 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && dut.ms_busy; cycle++) tick(1);
    check(!dut.ms_busy, "second D-client refill did not retire");
    axi_s.rready = 1'b0;

    axi_s.awaddr = BoundaryAddr;
    axi_s.awid = 4'h6;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "cross-line forwarded AW stalled");
    tick(1);
    axi_s.awvalid = 1'b0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata  = NewWord + XLEN'(beat + 3);
      axi_s.wstrb  = '1;
      axi_s.wlast  = beat == 1;
      axi_s.wvalid = 1'b1;
      for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
      check(axi_s.wready, "cross-line forwarded W stalled");
      tick(1);
      axi_s.wvalid = 1'b0;
    end
    axi_m.awready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.awvalid; cycle++) tick(1);
    check(
        axi_m.awvalid && axi_m.awid == 4'h6 && axi_m.awaddr == BoundaryAddr && axi_m.awlen == 8'd1,
        "cross-line outer AW shape");
    tick(1);
    axi_m.awready = 1'b0;
    axi_m.wready  = 1'b1;
    for (int beat = 0; beat < 2; beat++) begin
      for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
      check(axi_m.wvalid && axi_m.wdata == NewWord + XLEN'(beat + 3) && axi_m.wlast == (beat == 1),
            "cross-line outer W shape");
      tick(1);
    end
    axi_m.wready = 1'b0;
    axi_m.bid = 4'h6;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    probe_ready = 1'b0;
    probe_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !probe_seen; cycle++) begin
      check(!axi_s.bvalid, "cross-line B escaped before first Probe");
      if (probe_valid) begin
        check(probe_addr == LineAddr, "cross-line first Probe chose the wrong line");
        probe_seen = 1'b1;
      end else tick(1);
    end
    check(probe_seen, "cross-line first Probe missing");
    repeat (3) begin
      check(!axi_s.bvalid, "cross-line B escaped before first Probe Ack");
      tick(1);
    end
    probe_ready = 1'b1;
    tick(1);
    probe_ready = 1'b0;
    probe_seen  = 1'b0;
    for (int cycle = 0; cycle < 128 && !probe_seen; cycle++) begin
      check(!axi_s.bvalid, "cross-line B escaped before second Probe");
      if (probe_valid) begin
        check(probe_addr == OtherLineAddr, "cross-line second Probe chose the wrong line");
        probe_seen = 1'b1;
      end else tick(1);
    end
    check(probe_seen, "cross-line second Probe missing");
    repeat (3) begin
      check(!axi_s.bvalid, "cross-line B escaped before second Probe Ack");
      tick(1);
    end
    probe_ready  = 1'b1;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) outer_b_seen = 1'b1;
      tick(1);
      if (outer_b_seen) axi_m.bvalid = 1'b0;
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'h6 && axi_s.bresp == 2'b00,
          "cross-line forwarded B missing after both Probe Acks");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;

    // A clean victim Release can start after a forwarded burst's last W.
    // L1D waits for ReleaseAck before it can acknowledge a Probe for the
    // other owned line. C must therefore progress while the outer B waits.
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "Release overlap did not re-own first line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    send_l2_ar(OtherLineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "Release overlap did not re-own second line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready = 1'b0;
    axi_s.awaddr = LineAddr;
    axi_s.awid = 4'h8;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "Release overlap forwarded AW stalled");
    tick(1);
    axi_s.awvalid = 1'b0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata = NewWord + XLEN'(beat + 5);
      axi_s.wstrb = '1;
      axi_s.wlast = beat == 1;
      axi_s.wvalid = 1'b1;
      for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
      check(axi_s.wready, "Release overlap forwarded W stalled");
      tick(1);
      axi_s.wvalid = 1'b0;
    end
    axi_m.awready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.awvalid; cycle++) tick(1);
    check(axi_m.awvalid && axi_m.awid == 4'h8, "Release overlap outer AW missing");
    tick(1);
    axi_m.awready = 1'b0;
    axi_m.wready = 1'b1;
    for (int beat = 0; beat < 2; beat++) begin
      for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
      check(axi_m.wvalid && axi_m.wlast == (beat == 1), "Release overlap outer W missing");
      tick(1);
    end
    axi_m.wready = 1'b0;
    release_addr = OtherLineAddr;
    release_last = 1'b1;
    release_valid = 1'b1;
    for (int cycle = 0; cycle < 64 && !release_ready; cycle++) tick(1);
    check(release_ready, "Release overlap C buffer full");
    tick(1);
    release_valid = 1'b0;
    axi_m.bid = 4'h8;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !release_ack; cycle++) begin
      check(!axi_s.bvalid, "forwarded B escaped while C Release waited");
      check(!probe_valid && !dut.forward_replay_commit,
            "forwarded burst replay ran before overlapping ReleaseAck");
      tick(1);
    end
    check(release_ack, "C Release deadlocked behind forwarded B and blocked Probe");
    tick(1);
    probe_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !probe_seen; cycle++) begin
      if (probe_valid) begin
        check(probe_addr == LineAddr, "Release overlap probed wrong line");
        probe_seen = 1'b1;
      end else tick(1);
    end
    check(probe_seen, "forwarded Probe missing after ReleaseAck");
    probe_ready = 1'b1;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) outer_b_seen = 1'b1;
      tick(1);
      if (outer_b_seen) axi_m.bvalid = 1'b0;
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'h8,
          "forwarded B missing after overlapping ReleaseAck and ProbeAck");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;

    // The scalar path also holds a cacheable non-bufferable B while it
    // probes its owner. A separate C Release must be able to finish first.
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "scalar Release overlap did not re-own first line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    send_l2_ar(OtherLineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "scalar Release overlap did not re-own second line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready = 1'b0;
    send_l2_aw(LineAddr, 4'h9, 4'he);
    send_l2_w_full(NewWord + XLEN'(9));
    accept_l2_downstream_write(outer_id, outer_addr, outer_data, outer_strb, outer_last);
    check(outer_id == 4'h9 && outer_addr == LineAddr, "scalar Release overlap outer write missing");
    release_addr = OtherLineAddr;
    release_last = 1'b1;
    release_valid = 1'b1;
    for (int cycle = 0; cycle < 64 && !release_ready; cycle++) tick(1);
    check(release_ready, "scalar Release overlap C buffer full");
    tick(1);
    release_valid = 1'b0;
    axi_m.bid = 4'h9;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !release_ack; cycle++) begin
      check(!axi_s.bvalid, "scalar B escaped while C Release waited");
      check(!probe_valid && !dut.forward_scalar_commit,
            "forwarded scalar commit ran before overlapping ReleaseAck");
      tick(1);
    end
    check(release_ack, "C Release deadlocked behind scalar B and blocked Probe");
    tick(1);
    for (int cycle = 0; cycle < 128 && !probe_valid; cycle++) tick(1);
    check(probe_valid && probe_addr == LineAddr,
          "scalar Probe missing after overlapping ReleaseAck");
    probe_ready = 1'b1;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) outer_b_seen = 1'b1;
      tick(1);
      if (outer_b_seen) axi_m.bvalid = 1'b0;
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'h9,
          "scalar B missing after overlapping ReleaseAck and ProbeAck");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;

    // A same-line dirty ReleaseData must commit before the forwarded scalar
    // store. Its unrelated dirty word must survive the eventual W mask.
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "same-line ReleaseData did not re-own line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready = 1'b0;
    send_l2_aw(LineAddr, 4'ha, 4'he);
    send_l2_w_full(NewWord + XLEN'(10));
    accept_l2_downstream_write(outer_id, outer_addr, outer_data, outer_strb, outer_last);
    check(outer_id == 4'ha && outer_addr == LineAddr, "same-line ReleaseData outer write missing");
    release_has_data = 1'b1;
    for (int beat = 0; beat < LineBeats; beat++) begin
      release_addr = LineAddr + XLEN'(beat * (XLEN / 8));
      release_data = beat == 2 ? DirtyWord : '0;
      release_mask = beat == 2;
      release_last = beat == LineBeats - 1;
      release_valid = 1'b1;
      for (int cycle = 0; cycle < 64 && !release_ready; cycle++) tick(1);
      check(release_ready, "same-line ReleaseData beat stalled");
      tick(1);
      release_valid = 1'b0;
    end
    axi_m.bid = 4'ha;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !release_ack; cycle++) begin
      check(!axi_s.bvalid && !probe_valid && !dut.forward_scalar_commit,
            "same-line forwarded store passed dirty ReleaseData");
      tick(1);
    end
    check(release_ack, "same-line dirty ReleaseData deadlocked behind scalar B");
    tick(1);
    release_has_data = 1'b0;
    release_mask = 1'b0;
    for (int cycle = 0; cycle < 128 && !probe_valid; cycle++) tick(1);
    check(probe_valid && probe_addr == LineAddr,
          "same-line forwarded Probe missing after dirty ReleaseAck");
    probe_ready = 1'b1;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) outer_b_seen = 1'b1;
      tick(1);
      if (outer_b_seen) axi_m.bvalid = 1'b0;
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'ha,
          "same-line forwarded B missing after dirty ReleaseAck");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;
    send_l2_ar(LineAddr, 4'h1);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == NewWord + XLEN'(10),
          "same-line forwarded scalar word was not committed");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr + XLEN'(2 * (XLEN / 8)), 4'h1);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == DirtyWord,
          "same-line dirty ReleaseData word was lost during forwarded replay");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;

    // C must also make progress between the W beats of a forwarded burst.
    // The client can be waiting for ReleaseAck before it supplies the next W.
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "active-burst Release did not re-own first line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    send_l2_ar(OtherLineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "active-burst Release did not re-own second line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready = 1'b0;
    axi_s.awaddr = LineAddr;
    axi_s.awid = 4'hb;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "active-burst Release AW stalled");
    tick(1);
    axi_s.awvalid = 1'b0;
    axi_s.wdata = NewWord + XLEN'(11);
    axi_s.wstrb = '1;
    axi_s.wlast = 1'b0;
    axi_s.wvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
    check(axi_s.wready, "active-burst first W stalled");
    tick(1);
    axi_s.wvalid = 1'b0;
    check(dut.burst_active && dut.forward_cache_pending,
          "active-burst C test missed the resident-hit journal");
    axi_m.awready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.awvalid; cycle++) tick(1);
    check(axi_m.awvalid && axi_m.awid == 4'hb, "active-burst outer AW missing");
    tick(1);
    axi_m.awready = 1'b0;
    axi_m.wready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
    check(axi_m.wvalid && !axi_m.wlast, "active-burst outer first W missing");
    tick(1);
    axi_m.wready = 1'b0;
    release_addr = OtherLineAddr;
    release_has_data = 1'b0;
    release_mask = 1'b0;
    release_last = 1'b1;
    release_valid = 1'b1;
    for (int cycle = 0; cycle < 64 && !release_ready; cycle++) tick(1);
    check(release_ready, "active-burst C buffer full");
    tick(1);
    release_valid = 1'b0;
    axi_s.wdata = NewWord + XLEN'(12);
    axi_s.wlast = 1'b1;
    axi_s.wvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !release_ack; cycle++) begin
      check(dut.burst_active && !axi_s.wready && !axi_s.bvalid && !probe_valid,
            "active-burst W or B escaped before ReleaseAck");
      tick(1);
    end
    check(release_ack, "C Release deadlocked behind an unfinished forwarded burst");
    tick(1);
    for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
    check(axi_s.wready, "active-burst final W stayed blocked after ReleaseAck");
    tick(1);
    axi_s.wvalid = 1'b0;
    axi_m.wready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
    check(axi_m.wvalid && axi_m.wlast, "active-burst outer final W missing");
    tick(1);
    axi_m.wready = 1'b0;
    axi_m.bid = 4'hb;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !probe_valid; cycle++) tick(1);
    check(probe_valid && probe_addr == LineAddr, "active-burst Probe missing after outer B");
    probe_ready = 1'b1;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) outer_b_seen = 1'b1;
      tick(1);
      if (outer_b_seen) axi_m.bvalid = 1'b0;
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'hb,
          "active-burst B missing after C Release and Probe");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;

    // A dirty same-line ReleaseData may finish between forwarded W beats.
    // The later B replay must preserve its unrelated dirty word while
    // committing both forwarded words in order.
    send_l2_ar(LineAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid, "active dirty Release did not re-own the line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready = 1'b0;
    axi_s.awaddr = LineAddr;
    axi_s.awid = 4'hc;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "active dirty Release AW stalled");
    tick(1);
    axi_s.awvalid = 1'b0;
    axi_s.wdata = NewWord + XLEN'(13);
    axi_s.wstrb = '1;
    axi_s.wlast = 1'b0;
    axi_s.wvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
    check(axi_s.wready, "active dirty Release first W stalled");
    tick(1);
    axi_s.wvalid = 1'b0;
    check(dut.burst_active && dut.forward_cache_pending,
          "active dirty Release did not reach the resident-hit journal");
    axi_m.awready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.awvalid; cycle++) tick(1);
    check(axi_m.awvalid && axi_m.awid == 4'hc, "active dirty Release outer AW missing");
    tick(1);
    axi_m.awready = 1'b0;
    axi_m.wready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
    check(axi_m.wvalid && !axi_m.wlast, "active dirty Release outer first W missing");
    tick(1);
    axi_m.wready = 1'b0;
    release_has_data = 1'b1;
    for (int beat = 0; beat < LineBeats; beat++) begin
      release_addr = LineAddr + XLEN'(beat * (XLEN / 8));
      release_data = beat == 2 ? DirtyWord + XLEN'(1) : '0;
      release_mask = beat == 2;
      release_last = beat == LineBeats - 1;
      release_valid = 1'b1;
      for (int cycle = 0; cycle < 64 && !release_ready; cycle++) tick(1);
      check(release_ready, "active dirty ReleaseData beat stalled");
      tick(1);
      release_valid = 1'b0;
    end
    axi_s.wdata = NewWord + XLEN'(14);
    axi_s.wlast = 1'b1;
    axi_s.wvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !release_ack; cycle++) begin
      check(dut.burst_active && !axi_s.wready && !axi_s.bvalid && !probe_valid,
            "active dirty ReleaseData was bypassed by W, B or Probe");
      tick(1);
    end
    check(release_ack, "active dirty ReleaseData deadlocked between W beats");
    tick(1);
    release_has_data = 1'b0;
    release_mask = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.wready; cycle++) tick(1);
    check(axi_s.wready, "active dirty Release final W stayed blocked");
    tick(1);
    axi_s.wvalid = 1'b0;
    axi_m.wready = 1'b1;
    for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
    check(axi_m.wvalid && axi_m.wlast, "active dirty Release outer final W missing");
    tick(1);
    axi_m.wready = 1'b0;
    axi_m.bid = 4'hc;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 128 && !probe_valid; cycle++) tick(1);
    check(probe_valid && probe_addr == LineAddr,
          "active dirty Release replay did not probe its previous owner");
    probe_ready = 1'b1;
    outer_b_seen = 1'b0;
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      if (axi_m.bready && axi_m.bvalid) outer_b_seen = 1'b1;
      tick(1);
      if (outer_b_seen) axi_m.bvalid = 1'b0;
    end
    check(outer_b_seen && axi_s.bvalid && axi_s.bid == 4'hc && axi_s.bresp == 2'b00,
          "active dirty Release forwarded B missing");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;
    for (int word = 0; word < 3; word++) begin
      axi_s.rready = 1'b0;
      send_l2_ar(LineAddr + XLEN'(word * (XLEN / 8)), 4'h1);
      for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
      check(
          axi_s.rvalid && axi_s.rdata ==
            (word == 2 ? DirtyWord + XLEN'(1) : NewWord + XLEN'(13 + word)),
          "active dirty Release and forwarded W data did not merge");
      axi_s.rready = 1'b1;
      tick(1);
      axi_s.rready = 1'b0;
    end

    // A failed outer B must leave a D-owned line and its old data intact.
    send_l2_ar(BoundaryAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == NewWord + XLEN'(3),
          "failed-write setup did not re-own the first line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    probe_ready  = 1'b0;
    send_l2_aw(BoundaryAddr, 4'h7, 4'he);
    send_l2_w_full(FailedWord);
    check(
        dut.u_write_ctrl.wbuf[dut.d_rptr].lookup_hit
          && dut.u_write_ctrl.wbuf[dut.d_rptr].lookup_clients,
        "failed-write test did not reach the D-owned line");
    accept_l2_downstream_write(outer_id, outer_addr, outer_data, outer_strb, outer_last);
    check(outer_id == 4'h7 && outer_addr == BoundaryAddr && outer_data == FailedWord,
          "failed forwarded write outer shape");
    axi_m.bid = 4'h7;
    axi_m.bresp = 2'b10;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 64 && !axi_s.bvalid; cycle++) begin
      check(!probe_valid, "failed forwarded write probed the D-client owner");
      tick(1);
    end
    axi_m.bvalid = 1'b0;
    check(!probe_valid && axi_s.bvalid && axi_s.bid == 4'h7 && axi_s.bresp == 2'b10,
          "failed forwarded write lost the error B or probed the owner");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;
    // Inspect through the existing owner; a foreign Get would itself Probe
    // and revoke the client, obscuring whether the failed write preserved it.
    send_l2_ar(BoundaryAddr, 4'h2);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(
        !axi_m.arvalid && !probe_valid && axi_s.rvalid && axi_s.rid == 4'h2
          && axi_s.rdata == NewWord + XLEN'(3) && dut.dir_lookup_clients,
        "failed forwarded write changed data or client ownership");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    // The D client answers probes of this line only after the B of its own
    // write. The write must finish without a probe and keep the client bit.
    send_l2_aw(BoundaryAddr, 4'h2, 4'he);
    send_l2_w_full(NewWord + XLEN'(20));
    check(
        dut.u_write_ctrl.wbuf[dut.d_rptr].lookup_hit
          && dut.u_write_ctrl.wbuf[dut.d_rptr].lookup_clients,
        "own-write test did not reach the D-owned line");
    accept_l2_downstream_write(outer_id, outer_addr, outer_data, outer_strb, outer_last);
    check(outer_id == 4'h2 && outer_addr == BoundaryAddr && outer_data == NewWord + XLEN'(20),
          "own forwarded write outer shape");
    return_l2_downstream_b(4'h2, 2'b00);
    for (int cycle = 0; cycle < 64 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h2 && axi_s.bresp == 2'b00,
          "own forwarded write lost its B");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;

    // Writes with other IDs still probe the D client.
    send_l2_aw(LineAddr, 4'h4, 4'he);
    send_l2_w_full(NewWord + XLEN'(21));
    accept_l2_downstream_write(outer_id, outer_addr, outer_data, outer_strb, outer_last);
    axi_m.bid = 4'h4;
    axi_m.bvalid = 1'b1;
    for (int cycle = 0; cycle < 64 && !probe_valid; cycle++) tick(1);
    check(probe_valid && probe_addr == LineAddr && !axi_s.bvalid,
          "own forwarded write cleared the client bit");
    probe_ready = 1'b1;
    return_l2_downstream_b(4'h4, 2'b00);
    for (int cycle = 0; cycle < 64 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h4, "foreign write after an own write lost its B");
    axi_s.bready = 1'b1;
    tick(1);
    axi_s.bready = 1'b0;
    send_l2_ar(BoundaryAddr, 4'h1);
    for (int cycle = 0; cycle < 64 && !axi_s.rvalid; cycle++) tick(1);
    check(!axi_m.arvalid && axi_s.rvalid && axi_s.rdata == NewWord + XLEN'(20),
          "own forwarded write did not update the resident line");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
    $display("PASS: forwarded scalar and burst writes revoke D-client ownership XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l2_forwarded_error ----
// A forwarded cacheable burst changes resident data only after a successful
// outer B. A failed B preserves both the old target and older dirty bytes.
`include "rapt.svh"
`include "rapt_soc_if.svh"

module tb_l2_forwarded_error;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int LineBeats = 1 << `RAPT_L2_LINE_LEN;
  localparam logic [XLEN-1:0] LineAddr = XLEN'('h80000100);
  logic clock = 0;
  logic reset = 1;
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i  (rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_ready_i(1'b1),
      .axi_s,
      .axi_m
  ,
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"
  int replay_commits = 0;
  always @(posedge clock) begin
    if (!reset && dut.forward_replay_commit) begin
      replay_commits++;
      check(dut.g_boom_directory.u_directory.write_dirty,
            "successful forwarded burst did not mark its resident line dirty");
    end
  end

  initial begin
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [XLEN-1:0] expected_first, expected_last;
    logic [7:0] outer_len;
    bit accepted;
    init_l2_axi(0);
    tick(5);
    reset = 0;
    for (int cycle = 0; cycle < 1200 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "directory wipe timed out");

    send_l2_ar(LineAddr, 4'h1);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr && outer_len == 8'(LineBeats - 1), "initial refill shape");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h100 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && dut.ms_busy; cycle++) tick(1);
    check(!dut.ms_busy, "initial refill did not retire");

    // Leave an older forwarded miss in the first B slot. Its response may
    // arrive while a younger hit is still collecting W beats.
    axi_m.awready = 1;
    axi_m.wready = 1;
    for (int txn = 0; txn < 2; txn++) begin
      axi_s.awaddr = txn == 0 ? LineAddr + XLEN'(64) : LineAddr;
      axi_s.awid = txn == 0 ? 4'hc : 4'hd;
      axi_s.awlen = 8'd1;
      axi_s.awcache = 4'he;
      axi_s.awvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.awready;
      end
      check(accepted, "overlapping AW stalled");
      #1;
      axi_s.awvalid = 0;
      axi_s.wlast = 0;
      axi_s.wvalid = 1;
      axi_s.wdata = XLEN'('h300);
      axi_s.wstrb = '1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "overlapping W stalled");
      #1;
      axi_s.wvalid = 0;
      if (txn == 1) begin
        check(dut.forward_log_count == 1, "younger burst must retain a hit");
        return_l2_downstream_b(4'hc, 2'b00);
        check(axi_s.bvalid && axi_s.bid == 4'hc && replay_commits == 0,
              "older B consumed the younger journal");
        axi_s.bready = 1;
        tick(1);
        axi_s.bready = 0;
      end
      send_l2_w_full(XLEN'('h301));
      for (int cycle = 0; cycle < 64 && dut.burst_active; cycle++) tick(1);
      check(!dut.burst_active, "outer W did not drain");
    end
    axi_m.awready = 0;
    axi_m.wready = 0;
    return_l2_downstream_b(4'hd, 2'b10);
    check(axi_s.bvalid && axi_s.bid == 4'hd && axi_s.bresp == 2'b10 && replay_commits == 0,
          "younger error B lost or replayed");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;

    // Keep an older dirty word that a failed-write invalidation must preserve.
    send_l2_aw(LineAddr + XLEN'(3 * (XLEN / 8)), 4'h2);
    send_l2_w_full(XLEN'('hfeed));
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h2 && axi_s.bresp == 2'b00, "local dirty write response");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;

    // AWCACHE[0]=0 requires a real outer B, so this cacheable INCR remains
    // forwarded even though both beats are inside the resident line.
    axi_s.awaddr = LineAddr;
    axi_s.awid = 4'h4;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && !dut.burst_alloc_needs_read, "non-bufferable AW did not forward");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata = XLEN'('haa + beat);
      axi_s.wstrb = '1;
      axi_s.wlast = beat == 1;
      axi_s.wvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "forwarded W stalled");
      #1;
      axi_s.wvalid = 0;
    end
    axi_m.awready = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_m.awvalid;
    end
    check(accepted && axi_m.awaddr == LineAddr, "outer AW missing");
    #1;
    axi_m.awready = 0;
    axi_m.wready = 1;
    for (int beat = 0; beat < 2; beat++) begin
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_m.wvalid;
      end
      check(accepted, "outer W missing");
      #1;
    end
    axi_m.wready = 0;
    return_l2_downstream_b(4'h4, 2'b10);
    check(replay_commits == 0, "failed forwarded B replayed cached data");
    check(axi_s.bvalid && axi_s.bresp == 2'b10, "outer error B was not forwarded");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;

    axi_s.rready = 0;
    send_l2_ar(LineAddr, 4'h5);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == XLEN'('h100) && !axi_m.arvalid,
          "failed forwarded B changed the resident target word");
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;
    send_l2_ar(LineAddr + XLEN'(3 * (XLEN / 8)), 4'h6);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == XLEN'('hfeed) && !axi_m.arvalid,
          "failed forwarded B lost older dirty data");
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;

    // The same forwarded shape commits only after a successful outer B.
    axi_s.awaddr = LineAddr;
    axi_s.awid = 4'h8;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'he;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted, "successful forwarded AW stalled");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata = beat == 0 ? XLEN'('h55) : XLEN'('h66);
      axi_s.wstrb = beat == 0 ? (XLEN / 8)'(1) : '1;
      axi_s.wlast = beat == 1;
      axi_s.wvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "successful forwarded W stalled");
      #1;
      axi_s.wvalid = 0;
    end
    axi_m.awready = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_m.awvalid;
    end
    check(accepted && axi_m.awaddr == LineAddr, "successful outer AW missing");
    #1;
    axi_m.awready = 0;
    axi_m.wready = 1;
    for (int beat = 0; beat < 2; beat++) begin
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_m.wvalid;
      end
      check(accepted, "successful outer W missing");
      #1;
    end
    axi_m.wready = 0;
    check(!axi_s.arready && !axi_s.awready && !axi_s.bvalid,
          "forwarded hit escaped before the outer B");
    return_l2_downstream_b(4'h8, 2'b00);
    check(replay_commits == 2, "successful B did not replay both resident beats");
    check(axi_s.bvalid && axi_s.bresp == 2'b00, "successful B was not returned upstream");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    axi_s.rready = 0;
    send_l2_ar(LineAddr, 4'h9);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == XLEN'('h155) && !axi_m.arvalid,
          "successful masked forwarded write missed its resident target");
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;
    send_l2_ar(LineAddr + XLEN'(XLEN / 8), 4'ha);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == XLEN'('h66) && !axi_m.arvalid,
          "successful forwarded write missed its second beat");
    axi_s.rready = 1;
    tick(1);

    // Exercise all 256 journal entries with a legal byte-wide INCR burst
    // over four resident lines. The shared 40-beat Put pool drains as W
    // arrives, while the hit journal retains every byte until outer B.
    for (int line = 1; line < 4; line++) begin
      send_l2_ar(LineAddr + XLEN'(line * 64), 4'(line));
      accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
      check(outer_addr == LineAddr + XLEN'(line * 64) && outer_len == 8'(LineBeats - 1),
            "long-burst resident line refill shape");
      for (int beat = 0; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h200 + line * 16 + beat), beat == LineBeats - 1);
      for (int cycle = 0; cycle < 128 && dut.ms_busy; cycle++) tick(1);
      check(!dut.ms_busy, "long-burst resident refill did not retire");
    end
    axi_s.bready = 0;
    fork
      begin : long_upstream
        bit upstream_accepted;
        axi_s.awaddr = LineAddr;
        axi_s.awid = 4'hc;
        axi_s.awlen = 8'd255;
        axi_s.awsize = 3'd0;
        axi_s.awburst = 2'b01;
        axi_s.awcache = 4'he;
        axi_s.awvalid = 1;
        upstream_accepted = 0;
        for (int cycle = 0; cycle < 128 && !upstream_accepted; cycle++) begin
          @(posedge clock);
          upstream_accepted = axi_s.awready;
        end
        check(upstream_accepted, "long forwarded AW stalled");
        #1;
        axi_s.awvalid = 0;
        for (int beat = 0; beat < 256; beat++) begin
          axi_s.wdata = XLEN'(beat) << ((beat % (XLEN / 8)) * 8);
          axi_s.wstrb = (XLEN / 8)'(1 << (beat % (XLEN / 8)));
          axi_s.wlast = beat == 255;
          axi_s.wvalid = 1;
          upstream_accepted = 0;
          for (int cycle = 0; cycle < 1024 && !upstream_accepted; cycle++) begin
            @(posedge clock);
            upstream_accepted = axi_s.wready;
          end
          check(upstream_accepted, "long forwarded W stalled");
          #1;
          axi_s.wvalid = 0;
        end
      end
      begin : long_downstream
        bit downstream_accepted;
        axi_m.awready = 1;
        downstream_accepted = 0;
        for (int cycle = 0; cycle < 128 && !downstream_accepted; cycle++) begin
          @(posedge clock);
          downstream_accepted = axi_m.awvalid;
        end
        check(downstream_accepted && axi_m.awlen == 8'd255 && axi_m.awsize == 3'd0,
              "long forwarded outer AW shape");
        #1;
        axi_m.awready = 0;
        axi_m.wready = 1;
        for (int beat = 0; beat < 256; beat++) begin
          bit seen;
          seen = 0;
          for (int cycle = 0; cycle < 1024 && !seen; cycle++) begin
            @(posedge clock);
            seen = axi_m.wvalid;
          end
          check(seen && axi_m.wlast == (beat == 255), "long forwarded outer W shape");
        end
        #1;
        axi_m.wready = 0;
      end
    join
    check(dut.forward_log_count == 9'd256 && replay_commits == 2,
          "long burst did not retain all resident hit beats");
    axi_m.bid = 4'hc;
    axi_m.bresp = 2'b00;
    axi_m.bvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 2000 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_m.bready;
    end
    check(accepted, "long forwarded B replay timed out");
    #1;
    axi_m.bvalid = 0;
    check(replay_commits == 258, "long forwarded B skipped or repeated a journal beat");
    check(axi_s.bvalid && axi_s.bresp == 2'b00, "long forwarded B missing upstream");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    expected_first = '0;
    expected_last = '0;
    for (int byte_index = 0; byte_index < XLEN / 8; byte_index++) begin
      expected_first[byte_index*8+:8] = 8'(byte_index);
      expected_last[byte_index*8+:8] = 8'(256 - (XLEN / 8) + byte_index);
    end
    axi_s.rready = 0;
    send_l2_ar(LineAddr, 4'hd);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == expected_first && !axi_m.arvalid,
          "long forwarded burst missed its first cached word");
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;
    send_l2_ar(LineAddr + XLEN'(256 - (XLEN / 8)), 4'he);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == expected_last && !axi_m.arvalid,
          "long forwarded burst missed its final cached word");
    $display("PASS: forwarded B error/success and 256-beat replay XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l2_hit_stream ----
// Run with the default-w4-l2 preset. A resident INCR refill should deliver
// every word in order and sustain one beat per cycle across the bank boundary.
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_l2_hit_stream;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int Words = 64 / (XLEN / 8);
  localparam logic [XLEN-1:0] Base = XLEN'('h80000100);
  logic clock = 1'b0, reset = 1'b1;
  always #5 clock = ~clock;
  axi4_if #(.XLEN(XLEN)) axi_s ();
  axi4_if #(.XLEN(XLEN)) axi_m ();

  rapt_l2 #(
      .Inclusive(0)
  ) dut (
      .clock,
      .reset,
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .axi_s,
      .axi_m,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_valid_o(),
      .probe_addr_o(),
      .probe_ready_i(1'b0),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .probe_release_ready_o(),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .release_ready_o(),
      .release_ack_o(),
      .l1d_writeback_pending_i(1'b0),
      .probe_window_o()
  );
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  function automatic logic [XLEN-1:0] word_data(input int word_index);
    return XLEN'(64'hac_dc_f0_0d_17_00_00_00) ^ XLEN'(word_index);
  endfunction

  task automatic check_beat(input int word_index);
    check(axi_s.rvalid && axi_s.rid == 4'h8 && axi_s.rresp == 0, "missing resident beat");
    check(axi_s.rdata == word_data(word_index), "resident read selected the wrong bank word");
    check(axi_s.rlast == (word_index == Words - 1), "incorrect resident burst length");
    check(!axi_m.arvalid, "resident line triggered an outer refill");
  endtask

  function automatic logic [XLEN-1:0] miss_data(input int word_index);
    return XLEN'(64'h55_aa_33_cc_19_00_00_00) ^ XLEN'(word_index);
  endfunction

  localparam logic [XLEN-1:0] Other = Base + XLEN'('h10040);
  localparam logic [XLEN-1:0] Cold = Base + XLEN'('h10080);
  localparam logic [XLEN-1:0] NewWord = XLEN'('h1122abcd);

  task automatic stream_with_put(input bit collide);
    int next_bank, put_bank, beats, cycles;
    axi_s.rready = 0;
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf);
    for (int i = 0; i < 64 && !axi_s.rvalid; i++) tick(1);
    check_beat(0);
    next_bank = ((int'(dut.r_word) + 1) / (64 / XLEN)) % 4;
    put_bank = (next_bank + (collide ? 0 : 2)) % 4;
    // This younger AW must handshake with the older read held at RREADY=0.
    send_l2_aw(Other + XLEN'(8 * put_bank), 4'h5);
    tick(3);
    axi_s.rready = 1;
    axi_s.wvalid = 1;
    axi_s.wdata = NewWord;
    axi_s.wstrb = '1;
    #1;
    check(axi_s.wready && dut.stream_hit == !collide, "incorrect next-bank grant");
    beats = 0;
    cycles = 0;
    while (beats < Words && cycles < Words + 5) begin
      if (axi_s.rvalid) begin
        check_beat(beats);
        beats++;
      end
      tick(1);
      axi_s.wvalid = 0;
      cycles++;
    end
    check(beats == Words && (collide || cycles == Words), "lost beat or disjoint-bank bubble");
    tick(4);
  endtask

  task automatic check_read_word(input logic [XLEN-1:0] expected);
    for (int i = 0; i < 64 && !axi_s.rvalid; i++) tick(1);
    check(axi_s.rvalid && axi_s.rlast && axi_s.rresp == 0 && axi_s.rdata == expected,
          "read returned stale data or an error");
    axi_s.rready = 1;
    tick(1);
  endtask

  // RV64 WRAP16 covers two cache lines. Starting near the first line's
  // end revisits it after consuming the entire second line.
  task automatic wrapping_read();
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr, expected;
    logic [7:0] len;
    int beats, word_idx;
    send_l2_ar(Base + 64, 4'hb);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Base + 64 && len == 8'(Words - 1), "second WRAP line refill");
    for (int w = 0; w < Words; w++) return_l2_downstream_r(id, miss_data(w), w == Words - 1);
    tick(64);
    send_l2_ar_len(Base + 48, 4'h8, 15, 2'b10, 4'hf);
    axi_s.awvalid = 1;
    axi_s.awaddr = Base;
    axi_s.awid = 4'h7;
    beats = 0;
    for (int i = 0; i < 128 && beats < 16; i++) begin
      #1;
      check(!axi_s.awready, "younger write overtook a two-line WRAP");
      if (axi_s.rvalid) begin
        word_idx = (6 + beats) % 16;
        expected = word_idx >= Words ? miss_data(word_idx - Words)
            : word_idx == 0 ? NewWord : word_data(word_idx);
        check(axi_s.rdata == expected && axi_s.rresp == 0 && axi_s.rlast == (beats == 15),
              "WRAP returned stale or reordered data");
        beats++;
      end
      tick(1);
    end
    check(beats == 16, "WRAP stalled behind a younger AW");
    send_l2_aw(Base, 4'h7);
    send_l2_w_full(word_data(0));
  endtask

  task automatic read_write_order();
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr;
    logic [7:0] len;
    tick(64);
    stream_with_put(0);
    stream_with_put(1);
    // An older AW remains live through an entire unrelated streaming hit,
    // miss allocation, downstream refill and installation with W withheld.
    send_l2_aw(Other, 4'h6);
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf);
    for (int i = 0; i < 64 && !axi_s.rvalid; i++) tick(1);
    for (int w = 0; w < Words; w++) begin
      check_beat(w);
      tick(1);
    end
    axi_s.rready = 0;
    send_l2_ar(Cold, 4'ha);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Cold && len == 8'(Words - 1), "unrelated cold miss failed to allocate");
    for (int w = 0; w < Words; w++) return_l2_downstream_r(id, miss_data(w), w == Words - 1);
    check_read_word(miss_data(0));
    tick(32);
    check(!dut.ms_busy && dut.any_write_in_flight, "MSHR installation waited for unrelated W");
    // Same-set RAW: keep AR asserted until the older W commits.
    axi_s.araddr = Other;
    axi_s.arid = 4'h8;
    axi_s.arvalid = 1;
    axi_s.rready = 0;
    repeat (4) begin
      #1;
      check(!axi_s.arready, "read overtook older AW on the same line");
      tick(1);
    end
    send_l2_w_full(NewWord);
    send_l2_ar(Other, 4'h8);
    check_read_word(NewWord);
    // Same-set WAR: present a younger AW for Base while its read streams.
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf);
    for (int i = 0; i < 64 && !axi_s.rvalid; i++) tick(1);
    axi_s.awaddr = Base;
    axi_s.awid = 4'h7;
    axi_s.awvalid = 1;
    for (int w = 0; w < Words; w++) begin
      #1;
      check_beat(w);
      check(!axi_s.awready, "younger same-set AW overtook resident burst");
      tick(1);
    end
    send_l2_aw(Base, 4'h7);
    send_l2_w_full(NewWord);
    axi_s.rready = 0;
    send_l2_ar(Base, 4'h8);
    check_read_word(NewWord);
    $display("PASS: RV%0d independent AW/W, bank grants, MSHR allocation, RAW and WAR", XLEN);
  endtask

  int late_issues = 0;
  always @(posedge clock) if (dut.ms_late_response_issue) late_issues++;

  task automatic dirty_evict_with_mshr();
    localparam logic [XLEN-1:0] SetBase = Base + 512;
    localparam logic [XLEN-1:0] Stride = XLEN'(64) << `RAPT_L2_LEN;
    localparam logic [XLEN-1:0] Replacing = SetBase + `RAPT_L2_N_WAYS * Stride;
    localparam logic [XLEN-1:0] NextLine = SetBase + 256;
    logic [XLEN-1:0] line, addr, data;
    logic [IdW-1:0] slot, late_slot, victim_id;
    logic [XLEN/8-1:0] strb;
    logic [7:0] len;
    bit last;
    int old_late_issues;
    old_late_issues = late_issues;
    tick(32);
    // Every legal victim in this set carries a locally modified word.
    for (int way = 0; way < `RAPT_L2_N_WAYS; way++) begin
      line = SetBase + XLEN'(way) * Stride;
      send_l2_ar(line, 4'h2);
      accept_l2_downstream_ar(slot, addr, len);
      check(addr == line && len == 8'(Words - 1), "incorrect dirty victim setup refill");
      for (int w = 0; w < Words; w++) return_l2_downstream_r(slot, word_data(w), w == Words - 1);
      tick(32);
      send_l2_aw(line, 4'h5);
      send_l2_w_full(NewWord);
      tick(8);
    end
    // The last two words of a crossing burst come from different lines.
    send_l2_ar(NextLine, 4'h3);
    accept_l2_downstream_ar(slot, addr, len);
    for (int w = 0; w < Words; w++) begin
      return_l2_downstream_r(slot, ~word_data(w), w == Words - 1);
    end
    tick(32);
    send_l2_ar(SetBase + 64, 4'h9);
    accept_l2_downstream_ar(slot, addr, len);
    check(addr == SetBase + 64 && len == 8'(Words - 1), "independent refill address");
    send_l2_ar_len(NextLine - XLEN'(XLEN / 8), 4'ha, 1, 2'b01);
    accept_l2_downstream_ar(late_slot, addr, len);
    check(late_slot != slot && late_slot != 0 && addr == NextLine - 64,
          "cross-line burst did not allocate a separate nonzero MSHR");
    send_l2_ar(Replacing, 4'h8);
    accept_l2_downstream_write(victim_id, addr, data, strb, last);
    check(addr >= SetBase && addr < Replacing && (addr - SetBase) % Stride == 0,
          "writeback selected a victim outside the dirty set");
    check(data == NewWord && strb == '1 && !last, "dirty eviction lost the modified word");
    axi_m.wready = 1;
    for (int w = 1; w < Words; w++) begin
      for (int i = 0; i < 32 && !axi_m.wvalid; i++) tick(1);
      check(axi_m.wvalid && axi_m.wdata == word_data(w
            ) && axi_m.wstrb == '1 && axi_m.wlast == (w == Words - 1),
            "dirty eviction reordered the remaining words");
      tick(1);
    end
    axi_m.wready = 0;
    axi_s.rready = 0;
    for (int w = 0; w < Words; w++) return_l2_downstream_r(slot, miss_data(w), w == Words - 1);
    check(axi_s.rid == 4'h9, "wrong MSHR responded during dirty eviction");
    check_read_word(miss_data(0));
    for (int w = 0; w < Words; w++) begin
      return_l2_downstream_r(late_slot, NewWord ^ XLEN'(w), w == Words - 1);
    end
    tick(16);
    check(dut.ms_installed[int'(late_slot)] && dut.ms_late_response_pending[int'(late_slot)],
          "cross-line burst lost its response during dirty eviction");
    check(dut.ms_installed[int'(slot)], "independent MSHR waited for the dirty eviction B");
    return_l2_downstream_b(victim_id, 0);
    accept_l2_downstream_ar(slot, addr, len);
    check(addr == Replacing && len == 8'(Words - 1), "dirty replacement failed to refill");
    axi_s.rready = 0;
    for (int w = 0; w < Words; w++) return_l2_downstream_r(slot, word_data(w), w == Words - 1);
    check_read_word(word_data(0));
    axi_s.rready = 0;
    for (int w = 0; w < 2; w++) begin
      for (int c = 0; c < 64 && !axi_s.rvalid; c++) tick(1);
      check(axi_s.rvalid && axi_s.rid == 4'ha && axi_s.rresp == 0 && axi_s.rlast == (w == 1),
            "late MSHR response ID or length");
      check(axi_s.rdata == (w == 0 ? NewWord ^ XLEN'(Words - 1) : ~word_data(0)),
            "late MSHR read the wrong line or word");
      axi_s.rready = 1;
      tick(1);
    end
    check(late_issues == old_late_issues + 1, "missing late-response issue");
    $display("PASS: RV%0d nonzero late-response MSHR crosses to the next line", XLEN);
    $display("PASS: RV%0d unrelated MSHR responded and installed during dirty eviction", XLEN);
  endtask

  // A blocking dirty-victim refill enters R_HIT_DATA directly from
  // R_INSTALL_READ. A concurrent AW to a different way in another set followed
  // by a bank-colliding W must keep the installed line's held way across R_HIT.
  task automatic blocking_install_stream_with_put();
    localparam logic [XLEN-1:0] SetBase = Base + 1024;
    localparam logic [XLEN-1:0] Stride = XLEN'(64) << `RAPT_L2_LEN;
    localparam logic [XLEN-1:0] Replacing = SetBase + `RAPT_L2_N_WAYS * Stride;
    logic [XLEN-1:0] line, addr, data;
    logic [IdW-1:0] id, victim_id;
    logic [XLEN/8-1:0] strb;
    logic [7:0] len;
    bit last, held_bank_conflict;
    int put_bank, beats, cycles;
    // Install Other + Stride into way 1 of Other's set (Other is in way 0).
    send_l2_ar(Other + Stride, 4'h3);
    accept_l2_downstream_ar(id, addr, len);
    for (int w = 0; w < Words; w++) begin
      return_l2_downstream_r(id, NewWord ^ XLEN'(w), w == Words - 1);
    end
    tick(24);
    // Fill all ways of SetBase with dirty lines carrying distinct way payloads.
    for (int way = 0; way < `RAPT_L2_N_WAYS; way++) begin
      line = SetBase + XLEN'(way) * Stride;
      send_l2_ar(line, 4'h2);
      accept_l2_downstream_ar(id, addr, len);
      for (int w = 0; w < Words; w++) begin
        return_l2_downstream_r(id, (XLEN'(way + 1) << 24) ^ word_data(w), w == Words - 1);
      end
      tick(24);
      send_l2_aw(line, 4'h5);
      send_l2_w_full((XLEN'(way + 1) << 24) ^ word_data(0));
      tick(8);
    end
    axi_s.rready = 0;
    send_l2_ar_len(Replacing, 4'h8, 8'(Words - 1), 2'b01, 4'hf);
    accept_l2_downstream_write(victim_id, addr, data, strb, last);
    axi_m.wready = 1;
    for (int w = 1; w < Words; w++) begin
      for (int i = 0; i < 32 && !axi_m.wvalid; i++) tick(1);
      tick(1);
    end
    axi_m.wready = 0;
    return_l2_downstream_b(victim_id, 0);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Replacing && len == 8'(Words - 1), "blocking refill addr");
    for (int w = 0; w < Words; w++) return_l2_downstream_r(id, miss_data(w), w == Words - 1);
    for (int i = 0; i < 64 && !axi_s.rvalid; i++) tick(1);
    check(axi_s.rvalid && axi_s.rdata == miss_data(0), "blocking install beat 0");
    put_bank = ((int'(dut.r_word) + 1) / (64 / XLEN)) % 4;
    send_l2_aw(Other + Stride + XLEN'(8 * put_bank), 4'h5);
    tick(3);
    axi_s.rready = 1;
    axi_s.wvalid = 1;
    axi_s.wdata = NewWord;
    axi_s.wstrb = '1;
    #1;
    held_bank_conflict = dut.dir_lookup_hold_valid && dut.stream_put_conflict && axi_s.wready
        && !dut.stream_hit;
    beats = 0;
    cycles = 0;
    while (beats < Words && cycles < Words + 16) begin
      if (axi_s.rvalid) begin
        check(axi_s.rdata == miss_data(beats),
              "blocking install data corrupted after aw_during_hit");
        check(axi_s.rresp == 0 && axi_s.rlast == (beats == Words - 1), "blocking install response");
        beats++;
      end
      tick(1);
      axi_s.wvalid = 0;
      cycles++;
    end
    check(beats == Words, "blocking install burst lost beat");
    check(held_bank_conflict, "blocking install did not exercise the held-way bank conflict");
    $display("PASS: RV%0d blocking install R_HIT_DATA + aw_during_hit + bank collide", XLEN);
  endtask

  initial begin
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr;
    logic [7:0] len;
    int hit_beats, hit_cycles, miss_beats;
    init_l2_axi(1'b1);
    tick(4);
    reset = 1'b0;
    for (int c = 0; c < 1200 && !axi_s.awready; c++) tick(1);
    send_l2_ar(Base, 4'h8);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Base && len == 8'(Words - 1), "incorrect cold refill");
    for (int w = 0; w < Words; w++) return_l2_downstream_r(id, word_data(w), w == Words - 1);
    tick(64);
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf, 3'($clog2(XLEN / 8)));
    for (int c = 0; c < 64 && !axi_s.rvalid; c++) tick(1);
    for (int w = 0; w < Words; w++) begin
      check_beat(w);
      if (w == Words / 2 - 1) begin
        axi_s.rready = 1'b0;
        repeat (3) begin
          tick(1);
          check_beat(w);
        end
        axi_s.rready = 1'b1;
      end
      tick(1);
    end
    check(!axi_s.rvalid, "duplicate final beat");

    // Phase 2: stream a resident INCR hit on Base while an unrelated miss on
    // another set keeps ms_busy asserted and delivers concurrent SinkD beats.
    send_l2_ar(Base + XLEN'('h10040), 4'h9);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Base + XLEN'('h10040) && len == 8'(Words - 1), "incorrect concurrent miss");
    check(dut.ms_busy, "expected ms_busy during unrelated miss");
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf, 3'($clog2(XLEN / 8)));
    for (int c = 0; c < 64 && !axi_s.rvalid; c++) tick(1);
    hit_beats = 0;
    hit_cycles = 0;
    miss_beats = 0;
    while (hit_beats < Words && hit_cycles < 64) begin
      if (axi_s.rvalid && axi_s.rid == 4'h8) begin
        check_beat(hit_beats);
        hit_beats++;
      end
      // Inject a SinkD beat mid-stream to exercise stream_sinkd_conflict.
      if (hit_beats == 2 && miss_beats == 0) begin
        axi_m.rvalid = 1'b1;
        axi_m.rid = id;
        axi_m.rdata = miss_data(0);
        axi_m.rresp = 2'b00;
        axi_m.rlast = 1'b0;
      end else if (axi_m.rvalid && axi_m.rready) begin
        axi_m.rvalid = 1'b0;
        miss_beats++;
      end
      tick(1);
      if (axi_m.rvalid && axi_m.rready) begin
        axi_m.rvalid = 1'b0;
        miss_beats++;
      end
      hit_cycles++;
    end
    check(hit_beats == Words, "resident hit under ms_busy did not complete");
    check(hit_cycles <= Words + 4, "stream_hit did not stream under ms_busy");
    // Hold axi_s.rready low while completing remaining outer beats so we observe
    // the single-beat response for the unrelated miss cleanly.
    axi_s.rready = 1'b0;
    while (miss_beats < Words) begin
      return_l2_downstream_r(id, miss_data(miss_beats), miss_beats == Words - 1);
      miss_beats++;
    end
    for (int c = 0; c < 64 && !(axi_s.rvalid && axi_s.rid == 4'h9); c++) tick(1);
    check(axi_s.rvalid && axi_s.rid == 4'h9 && axi_s.rdata == miss_data(0) && axi_s.rlast,
          "unrelated miss returned corrupt data after stream_hit");
    axi_s.rready = 1'b1;
    tick(1);
    $display("PASS: RV%0d resident line (%0d beats) + stream_hit under ms_busy (%0d cycles)", XLEN,
             Words, hit_cycles);
    blocking_install_stream_with_put();
    read_write_order();
    if (XLEN == 64) wrapping_read();
    dirty_evict_with_mshr();
    $finish;
  end
endmodule

// ---- tb_l2_line_local_put ----
module tb_l2_line_local_put;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int LineBeats = 1 << `RAPT_L2_LINE_LEN;
  localparam logic [XLEN-1:0] LineAddr = XLEN'('h80000200);
  localparam logic [XLEN-1:0] ErrorAddr = XLEN'('h80000300);
  localparam logic [XLEN-1:0] NarrowMissAddr = XLEN'('h80000400);
  logic clock = 0;
  logic reset = 1;
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i  (rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_ready_i(1'b1),
      .axi_s,
      .axi_m
  ,
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  task automatic read_resident(input int word, input logic [XLEN-1:0] expected);
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr + XLEN'(word * (XLEN / 8)), 4'h3);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && !axi_m.arvalid && axi_s.rdata == expected && axi_s.rresp == 2'b00,
          $sformatf(
          "line-local Put readback word %0d got %h expected %h", word, axi_s.rdata, expected));
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
  endtask

  task automatic write_resident_shape(input logic [XLEN-1:0] addr, input logic [IdW-1:0] id,
                                      input logic [7:0] len, input logic [2:0] size,
                                      input logic [1:0] burst, input int shape);
    bit accepted;
    axi_s.awaddr = addr;
    axi_s.awid = id;
    axi_s.awlen = len;
    axi_s.awsize = size;
    axi_s.awburst = burst;
    axi_s.awcache = 4'hf;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "resident burst shape did not allocate locally");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat <= int'(len); beat++) begin
      case (shape)
        0: begin  // FIXED: two different bytes of the same word.
          axi_s.wdata = beat == 0 ? XLEN'('h55) : XLEN'('h6600);
          axi_s.wstrb = (XLEN / 8)'(1 << beat);
        end
        1: begin  // WRAP: word 7, then words 4, 5, 6.
          axi_s.wdata = XLEN'(beat == 0 ? 'h700 : 'h3ff + beat);
          axi_s.wstrb = '1;
        end
        default: begin  // Narrow INCR: four bytes of word 2.
          axi_s.wdata = XLEN'(((beat + 1) * 'h11) << (8 * beat));
          axi_s.wstrb = (XLEN / 8)'(1 << beat);
        end
      endcase
      axi_s.wlast = beat == int'(len);
      axi_s.wvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "resident shaped Put W stalled");
      #1;
      axi_s.wvalid = 0;
    end
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      check(!axi_m.awvalid && !axi_m.arvalid, "resident shaped Put reached outer memory");
      tick(1);
    end
    check(axi_s.bvalid && axi_s.bid == id && axi_s.bresp == 2'b00,
          "resident shaped Put returned the wrong local B");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
  endtask

  initial begin
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    bit accepted;
    init_l2_axi(0);
    tick(5);
    reset = 0;
    for (int cycle = 0; cycle < 1200 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "directory wipe timed out");

    // Two partial beats start at word one. BOOM's local Put policy fetches
    // the untouched words, merges the masks, and returns a local B.
    axi_s.awaddr = LineAddr + XLEN'(XLEN / 8);
    axi_s.awid = 4'h2;
    axi_s.awlen = 8'd1;
    axi_s.awsize = 3'($clog2(XLEN / 8));
    axi_s.awburst = 2'b01;
    axi_s.awcache = 4'hf;
    axi_s.awvalid = 1'b1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "short cacheable Put was not allocated");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata = beat == 0 ? XLEN'('haa) : XLEN'('hbeef);
      axi_s.wstrb = beat == 0 ? (XLEN / 8)'(1) : '1;
      axi_s.wlast = beat == 1;
      axi_s.wvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "short Put W stalled");
      #1;
      axi_s.wvalid = 0;
    end
    check(!axi_m.awvalid, "short allocated Put wrote through to memory");
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr && outer_len == 8'(LineBeats - 1),
          "short Put refill was not line aligned");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h100 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) begin
      check(!axi_m.awvalid, "short allocated Put issued an outer write");
      tick(1);
    end
    check(axi_s.bvalid && axi_s.bid == 4'h2 && axi_s.bresp == 2'b00,
          "short allocated Put did not return a local B");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    read_resident(0, XLEN'('h100));
    read_resident(1, XLEN'('h1aa));
    read_resident(2, XLEN'('hbeef));
    read_resident(3, XLEN'('h103));

    write_resident_shape(LineAddr + XLEN'(4 * (XLEN / 8)), 4'h6, 8'd1, 3'($clog2(XLEN / 8)), 2'b00,
                         0);
    read_resident(4, XLEN'('h6655));
    write_resident_shape(LineAddr + XLEN'(7 * (XLEN / 8)), 4'h7, 8'd3, 3'($clog2(XLEN / 8)), 2'b10,
                         1);
    read_resident(7, XLEN'('h700));
    read_resident(4, XLEN'('h400));
    read_resident(5, XLEN'('h401));
    read_resident(6, XLEN'('h402));
    write_resident_shape(LineAddr + XLEN'(2 * (XLEN / 8)), 4'h8, 8'd3, 3'd0, 2'b01, 2);
    read_resident(2, XLEN'('h44332211));

    // A narrow miss must accumulate all four byte lanes before it merges
    // them with the fetched word. Each Put beat addresses the same word.
    axi_s.awaddr = NarrowMissAddr + XLEN'(2 * (XLEN / 8));
    axi_s.awid = 4'h9;
    axi_s.awlen = 8'd3;
    axi_s.awsize = 3'd0;
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "narrow miss was not allocated locally");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 4; beat++) begin
      axi_s.wdata = XLEN'(((beat + 1) * 'h11) << (8 * beat));
      axi_s.wstrb = (XLEN / 8)'(1 << beat);
      axi_s.wlast = beat == 3;
      axi_s.wvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "narrow miss Put W stalled");
      #1;
      axi_s.wvalid = 0;
    end
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == NarrowMissAddr && outer_len == 8'(LineBeats - 1),
          "narrow miss refill was not line aligned");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h300 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h9 && axi_s.bresp == 2'b00 && !axi_m.awvalid,
          "narrow miss did not return a local B");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    axi_s.rready = 0;
    send_l2_ar(NarrowMissAddr + XLEN'(2 * (XLEN / 8)), 4'ha);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid && !axi_m.arvalid; cycle++) tick(1);
    check(axi_s.rvalid && !axi_m.arvalid && axi_s.rdata == XLEN'('h44332211),
          "narrow miss lost one or more Put byte lanes");
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;

    // A failed refill must return an error B and leave the target uncached.
    axi_s.awaddr = ErrorAddr + XLEN'(XLEN / 8);
    axi_s.awid = 4'h4;
    axi_s.awlen = 8'd1;
    axi_s.awvalid = 1;
    accepted = 0;
    for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
      @(posedge clock);
      accepted = axi_s.awready;
    end
    check(accepted && dut.burst_alloc_needs_read, "error-case short Put was not allocated");
    #1;
    axi_s.awvalid = 0;
    for (int beat = 0; beat < 2; beat++) begin
      axi_s.wdata = XLEN'('hcafe + beat);
      axi_s.wstrb = '1;
      axi_s.wlast = beat == 1;
      axi_s.wvalid = 1;
      accepted = 0;
      for (int cycle = 0; cycle < 128 && !accepted; cycle++) begin
        @(posedge clock);
        accepted = axi_s.wready;
      end
      check(accepted, "error-case short Put W stalled");
      #1;
      axi_s.wvalid = 0;
    end
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == ErrorAddr && outer_len == 8'(LineBeats - 1),
          "error-case short Put refill shape changed");
    for (int beat = 0; beat < LineBeats; beat++)
    return_l2_downstream_r(outer_id, XLEN'('h200 + beat), beat == LineBeats - 1,
                           beat == LineBeats - 1 ? 2'b10 : 2'b00);
    for (int cycle = 0; cycle < 128 && !axi_s.bvalid; cycle++) tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h4 && axi_s.bresp == 2'b10 && !axi_m.awvalid,
          "failed short Put returned the wrong B or wrote through");
    axi_s.bready = 1;
    tick(1);
    axi_s.bready = 0;
    send_l2_ar(ErrorAddr + XLEN'(XLEN / 8), 4'h5);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == ErrorAddr && outer_len == 8'(LineBeats - 1),
          "failed short Put left speculative data resident");
    $display("PASS: line-local INCR/FIXED/WRAP/narrow Put and error XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l2_ordered_mmio ----
module tb_l2_ordered_mmio;
  localparam int XLEN = 32;
  localparam int IdW = 4;
  localparam int L2LineBeats = 1 << `RAPT_L2_LINE_LEN;

  logic clock = 1'b0;
  logic reset = 1'b1;

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();

  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clock),
      .reset(reset),
      .axi_s(axi_s),
      .axi_m(axi_m)
  ,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_ready_i(1'b1),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  task automatic expect_upstream_r(input logic [XLEN-1:0] data, input logic last, input string msg);
    bit seen;
    begin
      seen = 1'b0;
      for (int wait_cycle = 0; wait_cycle < 32 && !seen; wait_cycle++) begin
        check(!axi_m.arvalid, {msg, ": L2 issued duplicate downstream AR"});
        if (axi_s.rvalid) begin
          check(axi_s.rdata == data, {msg, ": upstream rdata mismatch"});
          check(axi_s.rlast == last, {msg, ": upstream rlast mismatch"});
          tick(1);
          seen = 1'b1;
        end else begin
          tick(1);
        end
      end
      if (!seen) fail({msg, ": timed out waiting for upstream R"});
    end
  endtask

  `include "tb_l2_posted_tasks.svh"

  task automatic wait_l2_ready;
    for (int warmup = 0; warmup < (1 << `RAPT_L2_LEN) + 64 && !axi_s.awready; warmup++) tick(1);
    check(axi_s.awready, "L2 directory reset wipe did not complete");
  endtask

  initial begin
    logic [IdW-1:0] downstream_id;
    logic [XLEN-1:0] downstream_addr;
    logic [XLEN-1:0] downstream_data;
    logic [XLEN/8-1:0] downstream_strb;
    logic downstream_last;
    logic [7:0] downstream_len;

    init_l2_axi(1'b1);
    tick(5);
    reset = 1'b0;
    wait_l2_ready();

    send_l2_ar_len(32'h8000_2000, 4'h5, 8'd1, 2'b01);
    accept_l2_downstream_ar(downstream_id, downstream_addr, downstream_len);
    check(downstream_id == 4'h5, "cacheable burst miss changed downstream AR id");
    check(downstream_addr == 32'h8000_2000,
          "cacheable burst miss did not issue aligned line fill address");
    check(downstream_len == 8'(L2LineBeats - 1),
          "cacheable burst miss did not request a full L2 line");
    for (int beat = 0; beat < L2LineBeats; beat++) begin
      return_l2_downstream_r(4'h5, 32'ha500_0000 + XLEN'(beat), beat == (L2LineBeats - 1));
    end
    expect_upstream_r(32'ha500_0000, 1'b0, "cacheable burst miss first beat");
    expect_upstream_r(32'ha500_0001, 1'b1, "cacheable burst miss second beat");

    axi_s.bready = 1'b0;
    send_l2_aw(32'h1100_1800, 4'h1);
    send_l2_w(32'h0000_0041, 4'hf);
    tick(3);
    check(!axi_s.bvalid, "non-cacheable MMIO write produced posted upstream B");

    accept_l2_downstream_write(downstream_id, downstream_addr, downstream_data, downstream_strb,
                               downstream_last);
    check(downstream_id == 4'h1, "non-cacheable write id changed on downstream AW");
    tick(2);
    check(!axi_s.bvalid, "non-cacheable MMIO write B appeared before downstream B");
    return_l2_downstream_b(4'h1, 2'b00);
    check(axi_s.bvalid && axi_s.bid == 4'h1 && axi_s.bresp == 2'b00,
          "non-cacheable MMIO write did not forward downstream B");
    axi_s.bready = 1'b1;
    tick(1);

    axi_s.bready = 1'b0;
    send_l2_aw(32'h8000_1000, 4'h2);
    send_l2_w(32'hcafe_babe, 4'hf);
    tick(1);
    check(axi_s.bvalid && axi_s.bid == 4'h2, "cacheable DDR write was not posted upstream");
    check(!axi_m.awvalid || !axi_m.awready,
          "testbench unexpectedly accepted posted write downstream early");
    axi_s.bready = 1'b1;
    tick(1);
    accept_l2_downstream_write(downstream_id, downstream_addr, downstream_data, downstream_strb,
                               downstream_last);
    return_l2_downstream_b(4'h2, 2'b00);
    tick(1);

    send_l2_aw(32'h1100_1800, 4'h3);
    send_l2_w(32'h0000_0042, 4'hf);
    send_l2_ar(32'h1100_1804, 4'h4);
    tick(3);
    check(!axi_m.arvalid, "non-cacheable read bypassed an older MMIO write");
    accept_l2_downstream_write(downstream_id, downstream_addr, downstream_data, downstream_strb,
                               downstream_last);
    return_l2_downstream_b(4'h3, 2'b00);
    tick(2);
    check(axi_m.arvalid && axi_m.araddr == 32'h1100_1804 && axi_m.arid == 4'h4,
          "non-cacheable read did not issue after older write drained");
    $display("PASS: L2 ordered-MMIO xsim checks passed");

    reset = 1'b1;
    init_l2_axi(1'b0);
    tick(2);
    reset = 1'b0;
    wait_l2_ready();

    send_posted_write(32'h8000_0000, 32'h1111_0000, 4'h2);
    send_posted_write(32'h8000_0004, 32'h2222_0000, 4'h2);

    axi_s.awaddr  = 32'h8000_0008;
    axi_s.awid    = 4'h2;
    axi_s.awlen   = 8'd0;
    axi_s.awsize  = 3'd2;
    axi_s.awburst = 2'b01;
    axi_s.awvalid = 1'b1;
    tick(4);
    check(!axi_s.awready, "third AW was accepted while both posted slots were full");

    accept_l2_downstream_write(downstream_id, downstream_addr, downstream_data, downstream_strb,
                               downstream_last);
    check(downstream_id == 4'h2, "first downstream write id mismatch");
    check(downstream_addr == 32'h8000_0000, "first downstream write addr mismatch");
    check(downstream_data == 32'h1111_0000, "first downstream write data mismatch");
    check(downstream_strb == 4'hf, "first downstream write strobe mismatch");
    check(downstream_last, "first downstream write did not assert wlast");
    return_l2_downstream_b(4'h2, 2'b00);

    do @(posedge clock); while (!axi_s.awready);
    #1;
    axi_s.awvalid = 1'b0;
    send_l2_w_full(32'h3333_0000);
    expect_posted_b(4'h2);

    send_l2_ar(32'h1100_1000, 4'h4);
    tick(4);
    check(!axi_m.arvalid, "MMIO read bypassed posted DDR writes still draining");

    accept_l2_downstream_write(downstream_id, downstream_addr, downstream_data, downstream_strb,
                               downstream_last);
    check(downstream_addr == 32'h8000_0004, "second downstream write addr mismatch");
    check(downstream_data == 32'h2222_0000, "second downstream write data mismatch");
    check(downstream_strb == 4'hf, "second downstream write strobe mismatch");
    check(downstream_last, "second downstream write did not assert wlast");
    return_l2_downstream_b(4'h2, 2'b00);
    tick(2);
    check(!axi_m.arvalid, "MMIO read issued before final posted write drained");

    accept_l2_downstream_write(downstream_id, downstream_addr, downstream_data, downstream_strb,
                               downstream_last);
    check(downstream_addr == 32'h8000_0008, "third downstream write addr mismatch");
    check(downstream_data == 32'h3333_0000, "third downstream write data mismatch");
    check(downstream_strb == 4'hf, "third downstream write strobe mismatch");
    check(downstream_last, "third downstream write did not assert wlast");
    return_l2_downstream_b(4'h2, 2'b00);

    accept_l2_downstream_ar(downstream_id, downstream_addr, downstream_len);
    check(downstream_id == 4'h4, "MMIO read id mismatch after writes drained");
    check(downstream_addr == 32'h1100_1000, "MMIO read addr mismatch after writes drained");

    $display("PASS: L2 posted write stream xsim checks passed");
    $finish;
  end
endmodule

// ---- tb_l2_owned_read ----
// A Get from another client must probe a Trunk owner before returning data.
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_l2_owned_read;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int WordBytes = XLEN / 8;
  localparam int LineBeats = 64 / WordBytes;
  localparam logic [XLEN-1:0] LineAddr = XLEN'('h80000100);
  localparam logic [XLEN-1:0] DirtyAddr = LineAddr + XLEN'(2 * WordBytes);
  localparam logic [XLEN-1:0] DirtyWord = XLEN'('hfe123456);
  logic clock = 1'b0, reset = 1'b1;
  logic probe_valid, probe_ready = 1'b0;
  logic [XLEN-1:0] probe_addr;
  logic probe_release_valid = 1'b0, probe_release_ready;
  logic [XLEN-1:0] probe_release_addr = '0, probe_release_data = '0;
  logic release_valid = 1'b0, release_ready, release_ack;
  logic [XLEN-1:0] release_addr = '0, release_data = '0;
  logic release_has_data = 1'b0, release_mask = 1'b0, release_last = 1'b0;
  int directory_reads = 0;
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .probe_valid_o(probe_valid),
      .probe_addr_o(probe_addr),
      .probe_ready_i(probe_ready),
      .probe_release_valid_i(probe_release_valid),
      .probe_release_addr_i(probe_release_addr),
      .probe_release_data_i(probe_release_data),
      .probe_release_ready_o(probe_release_ready),
      .release_valid_i(release_valid),
      .release_addr_i(release_addr),
      .release_data_i(release_data),
      .release_has_data_i(release_has_data),
      .release_mask_i(release_mask),
      .release_last_i(release_last),
      .release_ready_o(release_ready),
      .release_ack_o(release_ack),
      .axi_s,
      .axi_m
  ,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .l1d_writeback_pending_i(1'b0)
  );
  always #5 clock = ~clock;
  always @(posedge clock)
    if (!reset && dut.dir_demand_read_valid && dut.dir_read_ready)
      directory_reads <= directory_reads + 1;
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  task automatic start_case;
    reset = 1'b1;
    probe_ready = 1'b0;
    probe_release_valid = 1'b0;
    release_valid = 1'b0;
    init_l2_axi(1'b1);
    tick(5);
    reset = 1'b0;
    for (int cycle = 0; cycle < 1100 && !axi_s.awready; cycle++) tick(1);
    check(axi_s.awready, "directory wipe timed out");
  endtask

  task automatic finish_context;
    axi_s.rready = 1'b1;
    for (int cycle = 0; cycle < 128 && (dut.ms_busy || dut.rs != 0 || axi_s.rvalid); cycle++)
      tick(1);
    check(!dut.ms_busy && dut.rs == 0 && !axi_s.rvalid, "read context did not retire");
    axi_s.rready = 1'b0;
  endtask

  task automatic fill_owner;
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    send_l2_ar(LineAddr, 4'h2);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    for (int beat = 0; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h1000 + beat), beat == LineBeats - 1);
    finish_context();
  endtask

  task automatic wait_probe;
    for (int cycle = 0; cycle < 128 && !probe_valid; cycle++) begin
      check(!axi_s.rvalid, "Get returned stale L2 data before probing its Trunk owner");
      check(!axi_m.arvalid && !axi_m.awvalid, "resident Get issued outer traffic");
      tick(1);
    end
    check(probe_valid && probe_addr == LineAddr, "Get did not probe the D-owner");
    check(!axi_s.rvalid, "Get response escaped before Probe Ack");
  endtask

  task automatic finish_probe(input bit with_data, input bit voluntary_release);
    if (voluntary_release) begin
      // C Release must pre-empt the waiting owner Probe. Only word two is dirty.
      for (int beat = 0; beat < LineBeats; beat++) begin
        release_addr = LineAddr + XLEN'(beat * WordBytes);
        release_data = DirtyWord;
        release_has_data = 1'b1;
        release_mask = beat == 2;
        release_last = beat == LineBeats - 1;
        release_valid = 1'b1;
        for (int cycle = 0; cycle < 128 && !release_ready; cycle++) tick(1);
        check(release_ready && !axi_s.rvalid, "C Release blocked behind Get Probe");
        tick(1);
        release_valid = 1'b0;
      end
      for (int cycle = 0; cycle < 128 && !release_ack; cycle++) begin
        check(!axi_s.rvalid, "Get escaped before C metadata commit");
        tick(1);
      end
      check(release_ack, "nested Get ReleaseAck timed out");
      check(!probe_valid, "Get still probed a client after ReleaseAck");
      tick(1);
    end else begin
      if (with_data) begin
        probe_release_addr = DirtyAddr;
        probe_release_data = DirtyWord;
        probe_release_valid = 1'b1;
        for (int cycle = 0; cycle < 64 && !probe_release_ready; cycle++) tick(1);
        check(probe_release_ready, "Get ProbeAckData was blocked");
        tick(1);
        probe_release_valid = 1'b0;
      end
      repeat (3) begin
        check(!axi_s.rvalid, "Get response escaped before the final Probe Ack");
        tick(1);
      end
      probe_ready = 1'b1;
      tick(1);
      probe_ready = 1'b0;
    end
  endtask

  task automatic expect_word(input logic [IdW-1:0] id, input logic [XLEN-1:0] data, input bit last);
    for (int cycle = 0; cycle < 128 && !axi_s.rvalid; cycle++) tick(1);
    check(
        axi_s.rvalid && axi_s.rid == id && axi_s.rdata == data
          && axi_s.rresp == 2'b00 && axi_s.rlast == last,
        "Get data, ID or burst shape mismatch");
    check(!probe_valid && !axi_m.arvalid && !axi_m.awvalid,
          "hit response repeated Probe or refill");
    tick(2);
    check(axi_s.rvalid && axi_s.rdata == data, "Get changed data under backpressure");
    axi_s.rready = 1'b1;
    tick(1);
    axi_s.rready = 1'b0;
  endtask

  task automatic run_primary(input int shape, input bit with_data,
                             input bit voluntary_release = 1'b0);
    int first_word, length, word_index, reads_before;
    logic [1:0] burst;
    start_case();
    fill_owner();
    // The requesting owner skips Probe, as BOOM's skipProbeN requires.
    send_l2_ar(DirtyAddr, 4'h2);
    expect_word(4'h2, XLEN'('h1002), 1'b1);
    finish_context();
    first_word = shape == 1 ? 1 : shape == 3 ? 3 : 2;
    length = shape == 0 ? 0 : shape == 3 ? 3 : 2;
    burst = shape == 2 ? 2'b00 : shape == 3 ? 2'b10 : 2'b01;
    send_l2_ar_len(LineAddr + XLEN'(first_word * WordBytes), 4'h1, 8'(length), burst);
    reads_before = directory_reads;
    wait_probe();
    finish_probe(with_data, voluntary_release);
    for (int beat = 0; beat <= length; beat++) begin
      word_index = shape == 2 ? first_word : shape == 3 ? (first_word + beat) % 4
                   : first_word + beat;
      expect_word(4'h1,
                  word_index == 2 && (with_data || voluntary_release)
                  ? DirtyWord : XLEN'('h1000 + word_index),
                  beat == length);
    end
    check(directory_reads == reads_before, "line-local Get burst re-read directory metadata");
    finish_context();
    // Granting the line again must re-mark ownership and preserve dirty metadata.
    send_l2_ar(DirtyAddr, 4'h2);
    expect_word(4'h2, with_data || voluntary_release ? DirtyWord : XLEN'('h1002), 1'b1);
    finish_context();
    send_l2_ar(DirtyAddr, 4'h1);
    wait_probe();
    check(dut.victim_dirty_q == (with_data || voluntary_release), "Get lost dirty metadata");
    finish_probe(1'b0, 1'b0);
    expect_word(4'h1, with_data || voluntary_release ? DirtyWord : XLEN'('h1002), 1'b1);
    finish_context();
    $display("PASS: primary Get shape=%0d data=%0d C=%0d, XLEN=%0d", shape, with_data,
             voluntary_release, XLEN);
  endtask

  task automatic run_secondary(input bit voluntary_release, input bit burst_read = 1'b0);
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    int reads_before;
    start_case();
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h2);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    send_l2_ar_len(DirtyAddr, 4'h1, burst_read ? 8'd2 : 8'd0, 2'b01);
    // A D secondary after the foreign Get must restore ownership cleared by Probe.
    send_l2_ar(LineAddr + XLEN'(3 * WordBytes), 4'h8);
    check(dut.ms_secondary_queue_valid[0], "secondary did not enter the primary MSHR");
    return_l2_downstream_r(outer_id, XLEN'('h1000), 1'b0);
    expect_word(4'h2, XLEN'('h1000), 1'b1);
    reads_before = directory_reads;
    for (int beat = 1; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h1000 + beat), beat == LineBeats - 1);
    wait_probe();
    finish_probe(1'b1, voluntary_release);
    expect_word(4'h1, DirtyWord, !burst_read);
    if (burst_read) begin
      expect_word(4'h1, XLEN'('h1003), 1'b0);
      expect_word(4'h1, XLEN'('h1004), 1'b1);
    end
    expect_word(4'h8, XLEN'('h1003), 1'b1);
    check(directory_reads == reads_before, "equal-tag secondary re-read directory metadata");
    finish_context();
    send_l2_ar(DirtyAddr, 4'h1);
    wait_probe();
    check(dut.victim_dirty_q, "secondary regrant lost dirty metadata");
    finish_probe(1'b0, 1'b0);
    expect_word(4'h1, DirtyWord, 1'b1);
    finish_context();
    $display("PASS: same-tag secondary Get and regrant, C=%0d burst=%0d XLEN=%0d",
             voluntary_release, burst_read, XLEN);
  endtask

  task automatic run_queued_grants;
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    int reads_before;
    start_case();
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h1);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    send_l2_ar(LineAddr + XLEN'(3 * WordBytes), 4'h2);
    send_l2_ar(DirtyAddr, 4'h4);
    return_l2_downstream_r(outer_id, XLEN'('h1000), 1'b0);
    expect_word(4'h1, XLEN'('h1000), 1'b1);
    reads_before = directory_reads;
    for (int beat = 1; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h1000 + beat), beat == LineBeats - 1);
    // Queuing the future D grant must not make the foreign primary an owner.
    // The first secondary commits ownership; the next foreign secondary probes it.
    expect_word(4'h2, XLEN'('h1003), 1'b1);
    wait_probe();
    finish_probe(1'b1, 1'b0);
    expect_word(4'h4, DirtyWord, 1'b1);
    check(directory_reads == reads_before, "queued equal-tag grants re-read the directory");
    finish_context();
    $display("PASS: queued grants acquire ownership in execution order, XLEN=%0d", XLEN);
  endtask

  task automatic release_beat(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] dirty_data,
                              input int beat);
    release_addr = addr + XLEN'(beat * WordBytes);
    release_data = dirty_data;
    release_has_data = 1'b1;
    release_mask = beat == 2;
    release_last = beat == LineBeats - 1;
    release_valid = 1'b1;
    for (int cycle = 0; cycle < 128 && !release_ready; cycle++) tick(1);
    check(release_ready, "replacement C beat stalled");
    tick(1);
    release_valid = 1'b0;
  endtask

  task automatic wait_release_ack;
    for (int cycle = 0; cycle < 128 && !release_ack; cycle++) tick(1);
    check(release_ack, "replacement ReleaseAck stalled");
    tick(1);
  endtask

  // Backpressure the primary R while the last secondary leaves its list. A
  // same-line Release arriving in this window changes the data and ownership.
  task automatic run_staged_release;
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    start_case();
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h2);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    send_l2_ar(DirtyAddr, 4'h1);
    for (int beat = 0; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h1000 + beat), beat == LineBeats - 1);
    for (int cycle = 0; cycle < 64 && !dut.ms_secondary_stage_valid; cycle++) tick(1);
    check(dut.ms_secondary_stage_valid && !dut.ms_secondary_queue_valid[0],
          "stalled primary did not leave the last secondary staged");
    release_beat(LineAddr, DirtyWord, 0);
    expect_word(4'h2, XLEN'('h1000), 1'b1);
    for (int beat = 1; beat < LineBeats; beat++) begin
      check(dut.ms_secondary_stage_valid && dut.ms_slot_valid[0],
            "secondary lost its slot during a same-set Release");
      release_beat(LineAddr, DirtyWord, beat);
    end
    wait_release_ack();
    expect_word(4'h1, DirtyWord, 1'b1);
    finish_context();
    $display("PASS: staged secondary observes intervening ReleaseData, XLEN=%0d", XLEN);
  endtask

  task automatic expect_writeback(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] base_data,
                                  input logic [XLEN-1:0] dirty_data);
    logic [IdW-1:0] write_id;
    logic [XLEN-1:0] write_addr, write_data;
    logic [XLEN/8-1:0] write_mask;
    logic write_last;
    for (int cycle = 0; cycle < 128 && !axi_m.awvalid; cycle++) begin
      check(!axi_m.arvalid, "cached metadata skipped a dirty replacement writeback");
      tick(1);
    end
    check(axi_m.awvalid && axi_m.awaddr == addr, "dirty replacement writeback missing");
    accept_l2_downstream_write(write_id, write_addr, write_data, write_mask, write_last);
    check(write_data == base_data && &write_mask && !write_last, "writeback first beat mismatch");
    axi_m.wready = 1'b1;
    for (int beat = 1; beat < LineBeats; beat++) begin
      for (int cycle = 0; cycle < 128 && !axi_m.wvalid; cycle++) tick(1);
      check(
          axi_m.wvalid && axi_m.wdata == (beat == 2 ? dirty_data : base_data + XLEN'(beat))
            && &axi_m.wstrb && axi_m.wlast == (beat == LineBeats - 1),
          "replacement writeback lost dirty data");
      tick(1);
    end
    axi_m.wready = 1'b0;
    return_l2_downstream_b(write_id, 2'b00);
  endtask

  task automatic run_invalid_way_first;
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    start_case();
    // Way 0 is owned by D-client; ways 1..7 are Invalid and must fill without probing way 0.
    fill_owner();
    for (int w = 1; w < 8; w++) begin
      logic [XLEN-1:0] line_w;
      line_w = LineAddr + XLEN'(w * 'h10000);
      send_l2_ar(line_w, 4'h1);
      check(!probe_valid, "Invalid-way-first replacement needlessly probed way 0");
      accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
      for (int beat = 0; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h3000 + w * 16 + beat), beat == LineBeats - 1);
      finish_context();
    end
    $display("PASS: invalid-way-first fills ways 1..7 without probing hot way 0, XLEN=%0d", XLEN);
  endtask

  task automatic run_replacement_metadata;
    logic [XLEN-1:0] next_line;
    logic [IdW-1:0] outer_id;
    logic [XLEN-1:0] outer_addr;
    logic [7:0] outer_len;
    next_line = LineAddr + XLEN'('h10000);
    start_case();
    // Occupy seven ways with tracked D clients. The nested Release leaves
    // the eighth way dirty and clientless, making it the eviction candidate
    // on each tag replay even though it was just touched.
    for (int w = 0; w < 7; w++) begin
      logic [XLEN-1:0] warm_line;
      warm_line = LineAddr + XLEN'((w + 2) * 'h10000);
      send_l2_ar(warm_line, 4'h2);
      accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
      for (int beat = 0; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h4000 + w * 16 + beat), beat == LineBeats - 1);
      finish_context();
    end
    axi_s.rready = 1'b0;
    send_l2_ar(LineAddr, 4'h2);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    send_l2_ar(next_line, 4'h8);
    send_l2_ar(DirtyAddr, 4'h4);
    return_l2_downstream_r(outer_id, XLEN'('h1000), 1'b0);
    expect_word(4'h2, XLEN'('h1000), 1'b1);
    // Hold C active while the primary finishes, then install it dirty.
    release_beat(LineAddr, DirtyWord, 0);
    for (int beat = 1; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h1000 + beat), beat == LineBeats - 1);
    for (int beat = 1; beat < LineBeats; beat++) release_beat(LineAddr, DirtyWord, beat);
    wait_release_ack();
    for (int cycle = 0; cycle < 128 && !dut.ms_installed[0]; cycle++) tick(1);
    check(dut.ms_installed[0], "primary MSHR did not install after nested ReleaseAck");
    expect_writeback(LineAddr, XLEN'('h1000), DirtyWord);
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == next_line, "different-tag secondary did not refill");
    return_l2_downstream_r(outer_id, XLEN'('h2000), 1'b0);
    expect_word(4'h8, XLEN'('h2000), 1'b1);
    // This blocking refill replaces the original MSHR's physical way, but
    // its old primary tag remains until all secondary lists have drained.
    release_beat(next_line, DirtyWord + XLEN'(1), 0);
    for (int beat = 1; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, XLEN'('h2000 + beat), beat == LineBeats - 1);
    for (int beat = 1; beat < LineBeats; beat++)
      release_beat(next_line, DirtyWord + XLEN'(1), beat);
    wait_release_ack();
    expect_writeback(next_line, XLEN'('h2000), DirtyWord + XLEN'(1));
    accept_l2_downstream_ar(outer_id, outer_addr, outer_len);
    check(outer_addr == LineAddr, "old-tag secondary did not reload after replacement");
    for (int beat = 0; beat < LineBeats; beat++)
      return_l2_downstream_r(outer_id, beat == 2 ? DirtyWord : XLEN'('h1000 + beat),
                             beat == LineBeats - 1);
    expect_word(4'h4, DirtyWord, 1'b1);
    finish_context();
    $display("PASS: cached MSHR metadata tracks different-tag dirty replacement, XLEN=%0d", XLEN);
  endtask

  initial begin
    run_primary(0, 1'b1);
    run_primary(0, 1'b0);
    run_primary(1, 1'b1);
    run_primary(2, 1'b1);
    run_primary(3, 1'b1);
    run_primary(0, 1'b1, 1'b1);
    run_secondary(1'b0);
    run_secondary(1'b1);
    run_secondary(1'b0, 1'b1);
    run_secondary(1'b1, 1'b1);
    run_queued_grants();
    run_invalid_way_first();
    run_staged_release();
    run_replacement_metadata();
    $display("PASS: owned Get coherence across primary/secondary/C paths, XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l2_pbmt ----
module tb_l2_pbmt;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int L2LineBeats = 1 << `RAPT_L2_LINE_LEN;

  logic clock = 1'b0;
  logic reset = 1'b1;

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();

  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clock),
      .reset(reset),
      .axi_s(axi_s),
      .axi_m(axi_m)
  ,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_ready_i(1'b1),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  task automatic expect_upstream_r(input logic [XLEN-1:0] data, input logic last, input string msg);
    bit seen;
    begin
      axi_s.rready = 1;
      seen = 1'b0;
      for (int wait_cycle = 0; wait_cycle < 32 && !seen; wait_cycle++) begin
        check(!axi_m.arvalid, {msg, ": L2 issued duplicate downstream AR"});
        if (axi_s.rvalid) begin
          check(axi_s.rdata == data, {msg, ": upstream rdata mismatch"});
          check(axi_s.rlast == last, {msg, ": upstream rlast mismatch"});
          tick(1);
          seen = 1'b1;
        end else begin
          tick(1);
        end
      end
      if (!seen) fail({msg, ": timed out waiting for upstream R"});
      axi_s.rready = 0;
    end
  endtask

  `include "tb_l2_posted_tasks.svh"

  task automatic wait_ar_attr(input logic [3:0] cache_attr, input logic [7:0] len);
    for (int c = 0; c < 64; c++) begin
      if (axi_m.arvalid) begin
        repeat (4) begin
          check(axi_m.arcache == cache_attr && axi_m.arlen == len,
                "L2 changed held AR attribute or expanded typed access");
          tick(1);
        end
        return;
      end
      check(!axi_s.rvalid, "typed read hit an existing cached alias");
      tick(1);
    end
    fail("L2 downstream AR missing");
  endtask
  initial begin
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr, data;
    logic [XLEN/8-1:0] strb;
    logic last;
    logic [7:0] len;
    logic [3:0] attr;
    for (int nc = 0; nc < 2; nc++) begin
      for (int hot = 0; hot < 2; hot++) begin
        for (int error = 0; error < 2; error++) begin
          reset = 1;
          init_l2_axi(0);
          axi_s.rready = 0;
          attr = nc ? 4'h2 : 4'h0;
          tick(4);
          reset = 0;
          // The 512 KiB preset clears one directory set per cycle after
          // reset, as the inclusive-cache reference does. Wait for the
          // public AXI ready signal instead of assuming a fixed warmup.
          for (int warmup = 0; warmup < (1 << `RAPT_L2_LEN) + 64 && !axi_s.awready; warmup++)
          tick(1);
          check(axi_s.awready, "L2 directory reset wipe did not complete");
          if (hot) begin
            send_l2_ar('h80000000, 5);
            wait_ar_attr(4'hf, 8'(L2LineBeats - 1));
            accept_l2_downstream_ar(id, addr, len);
            for (int beat = 0; beat < L2LineBeats; beat++)
            return_l2_downstream_r(5, 'h11111111, beat == L2LineBeats - 1);
            expect_upstream_r('h11111111, 1, "prime cache");
          end
          // A posted older write is still buffered when this typed read arrives.
          send_posted_write('h80001000, 'h44444444, 2);
          send_l2_ar('h80000000, 5, attr);
          axi_s.arcache = 4'hf;
          repeat (5) begin
            check(!axi_m.arvalid && !axi_s.rvalid, "typed read overtook buffered older write");
            tick(1);
          end
          accept_l2_downstream_write(id, addr, data, strb, last);
          repeat (4) begin
            check(!axi_m.arvalid, "typed read overtook unacknowledged older write");
            tick(1);
          end
          return_l2_downstream_b(2, 0);
          wait_ar_attr(attr, 0);
          accept_l2_downstream_ar(id, addr, len);
          check(addr == 'h80000000, "typed read changed PA");
          return_l2_downstream_r(5, 'h22222222, 1);
          expect_upstream_r('h22222222, 1, "typed read");
          send_l2_aw('h80000000, 2, attr);
          axi_s.awcache = 4'hf;
          send_l2_w_full('h33333333);
          repeat (5) begin
            check(axi_m.awvalid && axi_m.awcache == attr, "typed AW not held with attributes");
            check(!axi_s.bvalid, "typed RAM write was posted");
            tick(1);
          end
          accept_l2_downstream_write(id, addr, data, strb, last);
          repeat (4) begin
            check(!axi_s.bvalid, "typed write completed before downstream response");
            tick(1);
          end
          return_l2_downstream_b(2, error ? 2'b10 : 2'b00);
          for (int c = 0; c < 20 && !axi_s.bvalid; c++) tick(1);
          check(axi_s.bvalid && axi_s.bresp == (error ? 2'b10 : 2'b00),
                "typed write lost downstream response");
          axi_s.bready = 1;
          tick(1);
          axi_s.bready = 0;
          // Successful typed accesses neither allocate nor update a hot alias.
          // Errors invalidate aliases because external partial effects are possible.
          send_l2_ar('h80000000, 5);
          if (hot && !error) expect_upstream_r('h11111111, 1, "typed write touched cached alias");
          else begin
            wait_ar_attr(4'hf, 8'(L2LineBeats - 1));
            accept_l2_downstream_ar(id, addr, len);
            for (int beat = 0; beat < L2LineBeats; beat++)
            return_l2_downstream_r(5, 'h33333333, beat == L2LineBeats - 1);
            expect_upstream_r('h33333333, 1, "typed access/error must refill");
          end
        end
      end
    end
    $display("PASS: L2 NC/IO cold/hot bypass, no allocation/update, non-posted writes and errors");
    $finish;
  end
endmodule

// ---- tb_l2_refill_mshrs ----
module tb_l2_refill_mshrs #(
    parameter int XLEN = 64
);
  localparam int NumMshrs = XLEN == 64 ? 7 : 5;
  localparam int ID_W = 4;
  localparam int LineWords = 64 / (XLEN / 8);
  localparam int WrapBits = $clog2(16 * (XLEN / 8));
  logic clock = 1'b0;
  logic reset = 1'b1;
  logic alloc_valid = 1'b0;
  logic alloc_ready;
  logic alloc_reload = 1'b0;
  logic [2:0] alloc_slot = '0;
  logic retry_valid = 1'b0;
  logic [2:0] retry_slot = '0;
  logic [XLEN-1:0] alloc_addr = '0;
  logic [ID_W-1:0] alloc_inner_id = '0;
  logic [7:0] alloc_inner_len = '0;
  logic [2:0] alloc_inner_size = '0;
  logic [WrapBits-1:0] alloc_inner_wrap_mask = '0;
  logic [1:0] alloc_inner_burst = 2'b01;
  logic [3:0] alloc_cache = 4'hf;
  logic outer_arvalid;
  logic outer_arready = 1'b1;
  logic [XLEN-1:0] outer_araddr;
  logic [ID_W-1:0] outer_arid;
  logic [7:0] outer_arlen;
  logic [2:0] outer_arsize;
  logic [1:0] outer_arburst;
  logic [3:0] outer_arcache;
  logic outer_rvalid = 1'b0;
  logic outer_rready;
  logic outer_store_ready = 1'b1;
  logic [$clog2(LineWords)-1:0] outer_rbeat;
  logic [ID_W-1:0] outer_rid = '0;
  logic [XLEN-1:0] outer_rdata = '0;
  logic [1:0] outer_rresp = '0;
  logic outer_rlast = 1'b0;
  logic [NumMshrs-1:0] slot_valid;
  logic [NumMshrs-1:0] slot_done;
  logic [NumMshrs-1:0] slot_critical_ready;
  logic [LineWords-1:0] slot_beat_valid[NumMshrs];
  logic [1:0] slot_resp[NumMshrs];
  logic retire_valid = 1'b0;
  logic [2:0] retire_slot = '0;
  logic [LineWords-1:0] retire_beat_valid;
  logic [$clog2(LineWords)-1:0] retire_word = '0;
  logic [XLEN-1:0] retire_data;
  logic [1:0] retire_resp;
  logic [XLEN-1:0] retire_addr;
  logic [ID_W-1:0] retire_inner_id;
  logic [7:0] retire_inner_len;
  logic [2:0] retire_inner_size;
  logic [WrapBits-1:0] retire_inner_wrap_mask;
  logic [1:0] retire_inner_burst;
  logic [3:0] retire_cache;
  logic [NumMshrs-1:0] ar_seen = '0;

  rapt_l2_refill_mshrs #(
      .XLEN    (XLEN),
      .NumMshrs(NumMshrs)
  ) dut (
      .*
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"

  always_ff @(posedge clock) begin
    if (reset) ar_seen <= '0;
    else if (outer_arvalid && outer_arready) ar_seen[outer_arid[2:0]] <= 1'b1;
  end

  initial begin
    tick(3);
    reset = 1'b0;
    for (int slot = 0; slot < NumMshrs; slot++) begin
      alloc_valid = 1'b1;
      alloc_slot = 3'(slot);
      alloc_addr = XLEN'('h8000_0000 + slot * 64);
      alloc_inner_id = ID_W'(slot + 8);
      alloc_inner_len = 8'(slot);
      alloc_inner_size = 3'($clog2(XLEN / 8));
      alloc_inner_wrap_mask = WrapBits'(slot * 3 + 1);
      #1;
      check(alloc_ready, "refill context was unavailable");
      tick(1);
    end
    alloc_valid = 1'b0;
    tick(1);
    check(ar_seen == '1 && slot_valid == '1, "independent outer ARs were not issued");
    check(outer_arlen == 8'(LineWords - 1) && outer_arsize == 3'($clog2(XLEN / 8
          )) && outer_arburst == 2'b01, "outer refill geometry was not a 64-byte INCR line");

    // Return one beat per slot in reverse order on each round. Each RID has
    // its own fill counter, so all lines must remain independent.
    for (int beat = 0; beat < LineWords; beat++) begin
      for (int slot = NumMshrs - 1; slot >= 0; slot--) begin
        outer_rvalid = 1'b1;
        outer_rid = ID_W'(slot);
        outer_rdata = (XLEN'(slot) << 16) | XLEN'(beat);
        outer_rresp = slot == 3 && beat == 2 ? 2'b10 : 2'b00;
        outer_rlast = beat == LineWords - 1;
        if (beat == 0 && slot == NumMshrs - 1) begin
          outer_store_ready = 1'b0;
          #1;
          check(!outer_rready && outer_rbeat == '0,
                "bank backpressure did not hold the first outer beat");
          tick(1);
          outer_store_ready = 1'b1;
        end
        #1;
        check(outer_rready && outer_rbeat == $clog2(LineWords)'(beat),
              "interleaved RID lost its allocated context or beat index");
        tick(1);
      end
      if (beat == 0) begin
        for (int slot = 0; slot < NumMshrs; slot++) begin
          retire_slot = 3'(slot);
          #1;
          check(retire_beat_valid == LineWords'(1) && retire_data == (XLEN'(slot) << 16),
                "first refill beat was unavailable before line completion");
          check(slot_beat_valid[slot] == LineWords'(1),
                "per-slot received-beat bitmap missed its first word");
        end
      end
    end
    outer_rvalid = 1'b0;
    #1;
    check(slot_done == '1, "some interleaved fills did not complete");
    for (int slot = 0; slot < NumMshrs; slot++)
    check(slot_critical_ready[slot] == (slot != 3),
          "successful critical words were not retained, or error was exposed early");
    for (int slot = 0; slot < NumMshrs; slot++) begin
      retire_slot = 3'(slot);
      #1;
      check(
          retire_addr == XLEN'('h8000_0000 + slot * 64)
                && retire_inner_id == ID_W'(slot + 8) && retire_inner_len == 8'(slot),
          "inner request metadata was not retained by RID");
      check(retire_inner_wrap_mask == WrapBits'(slot * 3 + 1),
            "inner wrap mask was not retained by RID");
      check(retire_resp == (slot == 3 ? 2'b10 : 2'b00), "refill error was not retained per MSHR");
      check(slot_resp[slot] == retire_resp, "per-slot response did not match selected refill");
      check(retire_beat_valid == '1, "completed refill did not mark all beats valid");
      check(slot_beat_valid[slot] == '1, "completed per-slot beat bitmap was incomplete");
      for (int beat = 0; beat < LineWords; beat++) begin
        retire_word = $clog2(LineWords)'(beat);
        tick(1);
        check(retire_data == ((XLEN'(slot) << 16) | XLEN'(beat)),
              "refill data was corrupted by interleaving");
      end
      retire_word = '0;
      if (slot == 0) begin
        // A BOOM MSHR retains its same-set secondary lists while changing
        // tags. Reuse the completed outer context without freeing its RID.
        retire_valid = 1'b0;
        alloc_slot = 3'd0;
        alloc_addr = XLEN'('h8001_0000);
        alloc_inner_id = 4'd15;
        alloc_inner_len = '0;
        alloc_inner_wrap_mask = WrapBits'('h35);
        outer_arready = 1'b0;
        alloc_reload = 1'b1;
        alloc_valid = 1'b1;
        #1;
        check(alloc_ready, "completed refill context could not reload");
        tick(1);
        alloc_valid  = 1'b0;
        alloc_reload = 1'b0;
        #1;
        check(slot_valid[0] && !slot_done[0] && retire_beat_valid == '0,
              "reloaded context retained old refill status");
        check(slot_beat_valid[0] == '0,
              "reloaded context retained the previous line's received-beat bitmap");
        continue;
      end
      retire_valid = 1'b1;
      tick(1);
      retire_valid = 1'b0;
    end
    #1;
    check(slot_valid == NumMshrs'(1) && slot_done == '0, "retired refill slots were not freed");
    for (int cycle = 0; cycle < 8 && !outer_arvalid; cycle++) tick(1);
    check(outer_arvalid && outer_arid == 4'd0 && outer_araddr == XLEN'('h8001_0000),
          "reloaded context did not issue a fresh outer AR");
    outer_arready = 1'b1;
    tick(1);
    for (int beat = 0; beat < LineWords; beat++) begin
      outer_rvalid = 1'b1;
      outer_rid = 4'd0;
      outer_rdata = XLEN'('h9000_0000 + beat);
      outer_rresp = beat == 1 ? 2'b10 : 2'b00;
      outer_rlast = beat == LineWords - 1;
      tick(1);
    end
    outer_rvalid = 1'b0;
    retire_slot  = 3'd0;
    #1;
    check(
        slot_done[0] && retire_addr == XLEN'('h8001_0000)
          && retire_inner_id == 4'd15 && retire_resp == 2'b10
          && retire_inner_wrap_mask == WrapBits'('h35),
        "reloaded context did not retain its new request and refill error");
    retry_slot  = 3'd0;
    retry_valid = 1'b1;
    tick(1);
    retry_valid = 1'b0;
    #1;
    check(
        slot_valid[0] && !slot_done[0] && slot_beat_valid[0] == '0
              && slot_resp[0] == 2'b00 && retire_addr == XLEN'('h8001_0000)
              && retire_inner_id == 4'd15 && retire_inner_wrap_mask == WrapBits'('h35),
        "retry did not clear the failed fill while preserving its request");
    for (int cycle = 0; cycle < 8 && !outer_arvalid; cycle++) tick(1);
    check(outer_arvalid && outer_arid == 4'd0 && outer_araddr == XLEN'('h8001_0000),
          "retry did not reissue the same outer line");
    tick(1);
    for (int beat = 0; beat < LineWords; beat++) begin
      outer_rvalid = 1'b1;
      outer_rid = 4'd0;
      outer_rdata = XLEN'('ha000_0000 + beat);
      outer_rresp = 2'b00;
      outer_rlast = beat == LineWords - 1;
      tick(1);
    end
    outer_rvalid = 1'b0;
    #1;
    check(
        slot_done[0] && slot_beat_valid[0] == '1 && retire_resp == 2'b00
              && retire_data == XLEN'('ha000_0000),
        "successful retry retained the failed line's data or error");
    retire_valid = 1'b1;
    tick(1);
    retire_valid = 1'b0;
    #1;
    check(slot_valid == '0 && slot_done == '0, "retired refill slots were not freed");
    $display("PASS: RV%0d BOOM %0d-MSHR interleaved refill, reload, and ID remapping", XLEN,
             NumMshrs);
    $finish;
  end
endmodule

// ---- tb_l2_response_error ----
module tb_l2_response_error;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int LineBeats = 64 / (XLEN / 8);
`ifdef RAPT_TEST_BOOM_L2
  localparam int TestL2Len = `RAPT_L2_LEN;
`else
  localparam int TestL2Len = 2;
`endif
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_s ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi_m ();
  rapt_l2 #(
      .XLEN(XLEN),
      .ID_W(IdW),
      .L2_LEN(TestL2Len),
      .L2_LINE_LEN($clog2(LineBeats))
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clock),
      .reset(reset),
      .axi_s(axi_s),
      .axi_m(axi_m)
  ,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_ready_i(1'b1),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(1'b0)
  );
`ifdef RAPT_TEST_BOOM_L2
  int b_lookups = 0;
  int scalar_commits = 0;
  always @(posedge clock) if (!reset && dut.dir_error_lookup_request) b_lookups++;
  always @(posedge clock) begin
    if (!reset && dut.forward_scalar_commit) begin
      scalar_commits++;
      check(dut.g_boom_directory.u_directory.write_dirty,
            "successful forwarded scalar write was not marked dirty");
    end
  end
`endif
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  task automatic fill(input int error_beat, input logic [1:0] response);
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr;
    logic [7:0] len;
    accept_l2_downstream_ar(id, addr, len);
    check(len == 8'(LineBeats - 1), "miss did not request one cache line");
    for (int beat = 0; beat < LineBeats; beat++) begin
      @(negedge clock);
      axi_m.rid=id;
      axi_m.rdata=XLEN'('h100+beat);
      axi_m.rresp=beat==error_beat?response:2'b00;
      axi_m.rlast=beat==LineBeats-1;
      axi_m.rvalid=1;
      do @(posedge clock); while (!axi_m.rready);
      #1;
      axi_m.rvalid = 0;
    end
  endtask

  task automatic receive_error(input int beats, input logic [1:0] response);
    for (int beat = 0; beat < beats; beat++) begin
      bit seen;
      seen = 0;
      for (int i = 0; i < 80; i++) begin
        @(negedge clock);
        if (axi_s.rvalid) begin
          seen = 1;
          break;
        end
      end
      check(seen, "errored cache fill did not complete upstream request");
      repeat (4) begin
        check(
            axi_s.rvalid && axi_s.rid==4'h5 && axi_s.rresp==response &&
              axi_s.rlast==(beat==beats-1),
            "error response changed under backpressure");
        @(negedge clock);
      end
      axi_s.rready = 1;
      @(posedge clock);
      #1;
      axi_s.rready = 0;
    end
  endtask

  initial begin
    init_l2_axi(1);
    tick(4);
    reset = 0;
    for (int warmup = 0; warmup < (1 << TestL2Len) + 64 && !axi_s.awready; warmup++) tick(1);
    check(axi_s.awready, "L2 directory reset wipe timed out");
    tick(2);
    // Queue the next request while an early-restarted miss is still filling.
    // Its SRAM lookup must not coincide with the preceding line install.
    send_l2_ar_len(XLEN'('h80000100), 4'h5, 0, 1);
    fork
      fill(-1, 0);
      begin
        for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
        check(axi_s.rvalid && axi_s.rdata == XLEN'('h100), "early restart data");
        axi_s.rready = 1;
        tick(1);
        send_l2_ar_len(XLEN'('h80000100), 4'h5, 0, 1);
        for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
        check(axi_s.rvalid && axi_s.rdata == XLEN'('h100),
              "request after early restart read stale SRAM data");
        tick(1);
      end
    join
    tick(2);
    // An error before the requested word must complete with SLVERR, not retry
    // forever. Error on the final refill beat must be sticky as well.
    for (int mode = 0; mode < 2; mode++) begin
      axi_s.rready = 0;
      send_l2_ar_len(XLEN'('h80000000 + (LineBeats - 1) * (XLEN / 8)), 4'h5, 0, 1);
      fill(mode == 0 ? 0 : LineBeats - 1, mode == 0 ? 2'b10 : 2'b11);
      receive_error(1, mode == 0 ? 2'b10 : 2'b11);
      tick(3);
      check(!axi_m.arvalid, "failed read was retried after the upstream error");
    end
`ifdef RAPT_TEST_BOOM_L2
    // An error behind the requested word follows the early answer. The line is
    // read once more. If the error lasts, the slot must become free again.
    axi_s.rready = 1;
    send_l2_ar_len(XLEN'('h80000000), 4'h5, 0, 1);
    fork
      repeat (2) fill(LineBeats - 1, 2'b10);
      begin
        for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
        check(axi_s.rvalid && axi_s.rresp == 2'b00 && axi_s.rdata == XLEN'('h100),
              "early restart data before a refill error");
      end
    join
    for (int i = 0; i < 80 && !axi_s.awready; i++) begin
      check(!axi_m.arvalid, "lasting refill error was retried forever");
      tick(1);
    end
    check(axi_s.awready, "lasting refill error blocked later writes");
    axi_s.rready = 0;
`endif
    // A burst must return its complete remaining length even on an error.
    send_l2_ar_len(XLEN'('h80000000), 4'h5, 2, 1);
    fill(1, 2'b10);
    receive_error(3, 2'b10);
    tick(3);
    // None of the failed fills can install a line. A successful retry refills
    // from the external bus and subsequently serves the requested value.
    send_l2_ar_len(XLEN'('h80000000), 4'h5, 0, 1);
    fill(-1, 0);
    for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
    check(axi_s.rvalid && axi_s.rresp == 0 && axi_s.rdata == XLEN'('h100),
          "successful retry returned wrong data");
    axi_s.rready = 1;
    tick(2);
    // Cached bursts advance by ARSIZE, not the XLEN-wide SRAM bank width.
    for (int burst = 0; burst < 2; burst++) begin
      for (int size = 0; size <= $clog2(XLEN / 8); size++) begin
        @(negedge clock);
        axi_s.rready=0;
        axi_s.araddr=XLEN'('h80000000);
        axi_s.arid=5;
        axi_s.arlen=2;
        axi_s.arsize=3'(size);
        axi_s.arburst=2'(burst);
        axi_s.arvalid=1;
        do @(posedge clock); while (!axi_s.arready);
        #1;
        axi_s.arvalid = 0;
        for (int beat = 0; beat < 3; beat++) begin
          int word_index;
          word_index = burst == 0 ? 0 : ((beat << size) / (XLEN / 8));
          for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
          check(
              axi_s.rvalid && axi_s.rresp==0 && axi_s.rdata==XLEN'('h100+word_index)
                && axi_s.rlast==(beat==2),
              "cached burst ignored ARSIZE or ARBURST");
          tick(2);
          axi_s.rready = 1;
          tick(1);
          axi_s.rready = 0;
        end
        tick(2);
      end
    end
    begin
      logic [IdW-1:0] id;
      logic [XLEN-1:0] addr, data;
      logic [XLEN/8-1:0] strb;
      logic last;
`ifdef RAPT_TEST_BOOM_L2
      // Keep an older dirty word in the line. Failed forwarded writes must
      // preserve both this word and the original value at their own address.
      axi_s.bready = 0;
      send_l2_aw(XLEN'('h80000000 + 3 * (XLEN / 8)), 4'h7, 4'hf);
      send_l2_w_full(XLEN'('hfeed));
      for (int i = 0; i < 80 && !axi_s.bvalid; i++) tick(1);
      check(axi_s.bvalid && axi_s.bresp == 2'b00, "older dirty write did not complete");
      axi_s.bready = 1;
      tick(1);
`endif
      // A non-bufferable cacheable write waits for the real outer B.
      axi_s.bready = 0;
      send_l2_aw(XLEN'('h80000000), 4'h6, 4'he);
      send_l2_w_full(XLEN'('hdeadbeef));
      tick(3);
      check(!axi_s.bvalid, "non-bufferable write completed before downstream B");
      accept_l2_downstream_write(id, addr, data, strb, last);
      return_l2_downstream_b(id, 2'b10);
`ifdef RAPT_TEST_BOOM_L2
      check(b_lookups == 0, "failed forwarded write changed the directory");
      check(scalar_commits == 0, "failed forwarded write changed the cache bank");
`endif
      check(axi_s.bvalid && axi_s.bresp == 2'b10, "write error was not forwarded");
      axi_s.bready = 1;
      tick(2);
      axi_s.rready = 0;
      send_l2_ar_len(XLEN'('h80000000), 4'h5, 0, 1);
`ifdef RAPT_TEST_BOOM_L2
      for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
      check(axi_s.rvalid && axi_s.rresp == 0 && axi_s.rdata == XLEN'('h100) && !axi_m.arvalid,
            "failed forwarded write lost the original cached word");
      axi_s.rready = 1;
      tick(2);
      axi_s.rready = 0;
      send_l2_ar_len(XLEN'('h80000000 + 3 * (XLEN / 8)), 4'h5, 0, 1);
      for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
      check(axi_s.rvalid && axi_s.rdata == XLEN'('hfeed) && !axi_m.arvalid,
            "failed forwarded write lost older dirty data");
`else
      fill(-1, 0);
      for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
      check(axi_s.rvalid && axi_s.rresp == 0 && axi_s.rdata == XLEN'('h100),
            "failed cache-hit write poisoned a later read");
`endif
      axi_s.rready = 1;
      tick(2);
`ifdef RAPT_TEST_BOOM_L2
      axi_s.bready = 0;
      send_l2_aw(XLEN'('h80000000), 4'h8, 4'he);
      send_l2_w(XLEN'('h55), (XLEN / 8)'(1));
      accept_l2_downstream_write(id, addr, data, strb, last);
      check(strb == (XLEN / 8)'(1), "forwarded byte mask changed");
      return_l2_downstream_b(id, 2'b00);
      check(b_lookups != 0, "successful forwarded write skipped its directory lookup");
      check(scalar_commits == 1, "successful forwarded write did not commit exactly once");
      check(axi_s.bvalid && axi_s.bresp == 2'b00, "successful forwarded B missing");
      axi_s.bready = 1;
      tick(2);
      axi_s.rready = 0;
      send_l2_ar_len(XLEN'('h80000000), 4'h5, 0, 1);
      for (int i = 0; i < 80 && !axi_s.rvalid; i++) tick(1);
      check(axi_s.rvalid && axi_s.rdata == XLEN'('h155) && !axi_m.arvalid,
            "successful forwarded write did not update the resident line");
      axi_s.rready = 1;
      tick(2);
`endif
    end
    $display("PASS: L2 refill errors, burst/backpressure, retry and forwarded scalar B RV%0d",
             XLEN);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "L2 error test watchdog");
  end
endmodule
