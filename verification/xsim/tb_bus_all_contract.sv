`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// ---- tb_bus_buffered_writeback ----
`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

module tb_bus_buffered_writeback;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Words = `RAPT_CACHE_LINE_BYTES / (XLEN / 8);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  mem_link_if #(.XLEN(XLEN)) mem ();
  l1i_bus_if #(.XLEN(XLEN)) l1i_bus ();
  l1d_bus_if #(.XLEN(XLEN)) l1d_bus ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();
  logic capture_valid = 0, capture_ready, busy, error;
  logic [XLEN-1:0] capture_addr = 0, write_addr, write_data;
  logic [Words-1:0] capture_dirty = 0;
  logic [Words*XLEN-1:0] capture_data = 0;
  logic write_valid, read_match, miss_match;
  logic mmio = 0;
  integer accepted = 0;
  integer accepted_before;

  rapt_bus #(
      .XLEN(XLEN),
      .PostedWrites(4),
      .PostedAckDelay(3)
  ) bus_dut (
      .clock,
      .reset,
      .mem,
      .l1i_bus,
      .l1d_bus,
      .csr_bcast,
      .cmu_bcast,
      .coherent_request(),
      .coherent_write(),
      .rd_req_cacheable()
  ,
      .coherent_ready(1'b1)
  );
  rapt_l1d_writeback #(
      .Xlen(XLEN),
      .LineWords(Words),
      .Entries(2),
      .Pipelined(1)
  ) wb (
      .clock,
      .reset,
      .capture_valid,
      .capture_ready,
      .capture_addr,
      .capture_dirty,
      .capture_data,
      .busy,
      .error,
      .retry(1'b0),
      .write_valid,
      .write_addr,
      .write_data,
      .write_accept(l1d_bus.waccept),
      .write_ready(l1d_bus.wready),
      .write_error(l1d_bus.werr),
      .store_line('0),
      .fill_line('0),
      .target_line('0),
      .store_match(),
      .fill_match(),
      .target_match(),
      .read_addr(XLEN'('h80000000)),
      .miss_addr(XLEN'('h80001000)),
      .read_match,
      .miss_match
  );
  assign l1d_bus.awvalid = mmio || write_valid;
  assign l1d_bus.wvalid = mmio || write_valid;
  assign l1d_bus.awaddr = mmio ? XLEN'('h10000000) : write_addr;
  assign l1d_bus.wdata = mmio ? XLEN'('h5a) : write_data;
  assign l1d_bus.wstrb = XLEN == 64 ? 8'hff : 8'h0f;
  assign l1d_bus.wzero = 0;
  assign l1d_bus.wpbmt = 0;
  assign l1d_bus.wpost = !mmio;
  assign l1d_bus.wbuffered = !mmio;
  assign l1d_bus.wmore = 0;
  always @(posedge clock)
    if (!reset && mem.wr_req_valid && mem.wr_req_ready) begin
      accepted <= accepted + 1;
      if (!mmio && mem.wr_req_data != XLEN'('h12340000) + (mem.wr_req_addr & XLEN'('h1fff)))
        $fatal(1, "write payload/address changed before acceptance");
    end

  task automatic tick(input int n = 1);
    repeat (n) @(posedge clock);
    #1;
  endtask
  task automatic check(input bit condition, input string message);
    if (!condition) $fatal(1, "%s", message);
  endtask
  task automatic capture(input logic [XLEN-1:0] address);
    check(capture_ready, "capture not ready");
    capture_addr = address;
    capture_dirty = Words'(3);
    for (int i = 0; i < Words; i++)
      capture_data[i*XLEN+:XLEN] = XLEN'('h12340000) + (address & XLEN'('h1fff)) + XLEN'(i*XLEN/8);
    capture_valid = 1;
    tick();
    capture_valid = 0;
  endtask
  task automatic reply(input bit failed = 0);
    mem.wr_rsp_valid = 1;
    mem.wr_rsp_error = failed;
    #1;
    check(l1d_bus.wready && l1d_bus.werr == failed, "buffered B owner/error lost");
    check(!l1d_bus.posted_error, "buffered error routed to write-through owner");
    tick();
    mem.wr_rsp_valid = 0;
    mem.wr_rsp_error = 0;
  endtask
  task automatic request_read(input logic [XLEN-1:0] address);
    l1d_bus.araddr = address;
    l1d_bus.arvalid = 1;
    #1;
    check(l1d_bus.rready, "read capture unavailable");
    tick();
    l1d_bus.arvalid = 0;
  endtask
  task automatic finish_read;
    tick();
    mem.rd_rsp_valid = 1;
    tick();
    mem.rd_rsp_valid = 0;
  endtask

  initial begin
    mem.wr_req_ready = 0;
    mem.wr_rsp_valid = 0;
    mem.wr_rsp_id = 2;
    mem.wr_rsp_error = 0;
    mem.rd_req_ready = 1;
    mem.rd_rsp_valid = 0;
    mem.rd_rsp_id = 2;
    mem.rd_rsp_last = 1;
    mem.rd_rsp_error = 0;
    mem.rd_rsp_data = 0;
    l1i_bus.arvalid = 0;
    l1i_bus.ar_ptw = 0;
    l1d_bus.arvalid = 0;
    l1d_bus.araddr = 0;
    l1d_bus.ar_mshr = 0;
    l1d_bus.ar_mshr_id = 0;
    l1d_bus.ar_ptw = 0;
    l1d_bus.arlen = 0;
    l1d_bus.noallocate = 0;
    l1d_bus.rpbmt = 0;
    l1d_bus.rstrb = XLEN == 64 ? 8'hff : 8'h0f;
    tick(2);
    reset = 0;
    capture(XLEN'('h80000000));
    capture(XLEN'('h80001000));
    tick(3);
    check(write_addr == XLEN'('h80000000) && !l1d_bus.wready, "stalled payload/ack");
    mem.wr_req_ready = 1;
    tick(5);
    check(accepted == 4, "four buffered writes did not issue before first B");
    check(busy && !write_valid && !capture_ready && read_match && miss_match,
          "issuing lost dirty data or line hazards before B");
    check(!l1d_bus.wready && l1d_bus.posted_busy && !l1d_bus.idle,
          "issue falsely completed a writeback/drain");
    request_read(XLEN'('h80002000));
    check(mem.rd_req_valid, "unrelated read blocked by buffered writes");
    finish_read();
    request_read(XLEN'('h80000000));
    check(!mem.rd_req_valid, "same-line read overtook queued writeback");
    reply();
    check(!mem.rd_req_valid && read_match, "first word B released whole line");
    reply();
    check(mem.rd_req_valid && !read_match && miss_match, "completed line not released");
    finish_read();
    mmio = 1;
    tick(2);
    check(!mem.wr_req_valid && accepted == 4, "MMIO overtook pending DDR writes");
    reply();
    check(!mem.wr_req_valid, "MMIO overtook final DDR write");
    reply();
    check(!busy && mem.wr_req_valid, "final B did not release MMIO");
    tick();
    check(accepted == 5 && !l1d_bus.wready, "MMIO was posted");
    reply();
    mmio = 0;
    tick();
    check(l1d_bus.idle, "drained bus remained busy");

    // Exercise simultaneous issue/retire across both word and entry boundaries.
    mem.wr_req_ready = 0;
    capture(XLEN'('h80000000));
    capture(XLEN'('h80001000));
    mem.wr_req_ready = 1;
    tick();
    repeat (3) begin
      reply();
      check(busy, "simultaneous issue/retire released buffer too early");
    end
    reply();
    check(!busy && accepted == 9, "simultaneous issue/retire lost a request");

    // A previously presented AR retains priority while its acceptance stalls.
    // Falling back to a synchronous WB here would still overtake that AR.
    accepted_before = accepted;
    mem.rd_req_ready = 0;
    request_read(XLEN'('h80000000));
    capture(XLEN'('h80000000));
    repeat (3) begin
      #1;
      check(mem.rd_req_valid && !mem.wr_req_valid && !l1d_bus.waccept,
            "buffered writeback overtook a held same-line AR");
      tick();
    end
    check(accepted == accepted_before, "held AR allowed writeback capture");
    mem.rd_req_ready = 1;
    tick();
    check(mem.wr_req_valid, "accepted AR failed to release writeback");
    finish_read();
    check(accepted == accepted_before + 2, "released writeback did not issue");
    reply();
    reply();
    check(!busy, "held-AR writeback did not drain");

    mem.wr_req_ready = 0;
    capture(XLEN'('h80000000));
    capture(XLEN'('h80001000));
    mem.wr_req_ready = 1;
    tick(5);
    reply();
    reply(1);
    check(error && busy && !write_valid && !capture_ready && read_match && miss_match,
          "late error discarded failing data or released ownership");
    reply();
    reply();
    tick(3);
    check(error && busy && read_match && miss_match && !write_valid,
          "younger B responses cleared fail-stop ownership");
    check(
        wb.dirty[wb.head][1] && wb.data[wb.head][XLEN+:XLEN] == (XLEN'('h12340000) + XLEN'(XLEN / 8)),
        "failing word payload was not retained");
    $display(
        "PASS: buffered writeback credits, B ownership, read/MMIO ordering and fail-stop RV%0d",
        XLEN);
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "buffered writeback timeout");
  end
endmodule


// ---- tb_bus_read_ownership ----
`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

module tb_bus_read_ownership;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW  = 4;

  logic clock = 1'b0;
  logic reset = 1'b1;

  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) mem ();
  l1i_bus_if #(.XLEN(XLEN)) l1i_bus ();
  l1d_bus_if #(.XLEN(XLEN)) l1d_bus ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();

  rapt_bus #(
      .XLEN(XLEN)
  ) dut (
      .clock,
      .mem,
      .l1i_bus,
      .l1d_bus,
      .csr_bcast,
      .cmu_bcast,
      .reset,
      .coherent_ready(1'b1)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic wait_l1i_ready;
    // Targeted PTW coherence captures the address before allowing acceptance.
    for (int wait_cycle = 0; wait_cycle < 64 && !l1i_bus.rready; wait_cycle++) tick(1);
  endtask

  task automatic submit_l1d(input logic [XLEN-1:0] address, input logic is_ptw);
    begin
      @(negedge clock);
      l1d_bus.araddr = address;
      l1d_bus.ar_ptw = is_ptw;
      l1d_bus.arvalid = 1'b1;
      #1;
      check(l1d_bus.rready, "L1D request was not captured");
      check(!l1d_bus.idle, "incoming D-side request advertised memory idle");
      @(posedge clock);
      @(negedge clock);
      l1d_bus.arvalid = 1'b0;
      #1;
      check(!l1d_bus.idle, "captured D-side request advertised memory idle");
    end
  endtask

  task automatic submit_l1i(input logic [XLEN-1:0] address, input logic is_ptw);
    begin
      @(negedge clock);
      l1i_bus.araddr = address;
      l1i_bus.ar_ptw = is_ptw;
      l1i_bus.rpbmt = {1'b0, is_ptw};
      l1i_bus.noallocate = 0;
      l1i_bus.arvalid = 1'b1;
      #1;
      wait_l1i_ready();
      check(l1i_bus.rready, "L1I request was not captured");
      @(posedge clock);
      @(negedge clock);
      l1i_bus.arvalid = 1'b0;
      @(posedge clock);
    end
  endtask

  task automatic expect_issue(input logic [3:0] expected_id,
                              input logic [XLEN-1:0] expected_address);
    begin
      for (int wait_cycle = 0; wait_cycle < 16; wait_cycle++) begin
        #1;
        if (mem.rd_req_valid) begin
          check(mem.rd_req_id == expected_id, $sformatf(
                "read request ID mismatch got=%0d expected=%0d addr=%08x",
                mem.rd_req_id,
                expected_id,
                mem.rd_req_addr
                ));
          check(mem.rd_req_addr == expected_address, $sformatf(
                "read request address mismatch got=%08x expected=%08x id=%0d",
                mem.rd_req_addr,
                expected_address,
                mem.rd_req_id
                ));
          @(posedge clock);
          return;
        end
        @(negedge clock);
      end
      fail("timed out waiting for downstream read request");
    end
  endtask

  task automatic drive_response(input logic [3:0] response_id, input logic [XLEN-1:0] response_data,
                                input logic response_last = 1'b1);
    begin
      @(negedge clock);
      mem.rd_rsp_id = response_id;
      mem.rd_rsp_data = response_data;
      mem.rd_rsp_last = response_last;
      mem.rd_rsp_valid = 1'b1;
      #1;
    end
  endtask

  task automatic finish_response;
    begin
      @(posedge clock);
      @(negedge clock);
      mem.rd_rsp_valid = 1'b0;
      mem.rd_rsp_last = 1'b0;
    end
  endtask

  initial begin
    mem.rd_req_ready = 1'b0;
    mem.rd_rsp_valid = 1'b0;
    mem.rd_rsp_id = '0;
    mem.rd_rsp_data = '0;
    mem.rd_rsp_last = 1'b0;
    mem.rd_rsp_error = 1'b0;
    mem.wr_req_ready = 1'b1;
    mem.wr_rsp_valid = 1'b0;
    mem.wr_rsp_id = '0;
    mem.wr_rsp_error = 1'b0;

    l1d_bus.iptw_hit = 0;
    l1d_bus.iptw_data = 0;
    l1d_bus.store_turn = 0;
    l1i_bus.arvalid = 1'b0;
    l1i_bus.araddr = '0;
    l1i_bus.arburst = 1'b0;
    l1i_bus.ar_ptw = 1'b0;

    l1d_bus.arvalid = 1'b0;
    l1d_bus.araddr = '0;
    l1d_bus.rstrb = 8'h0f;
    l1d_bus.arlen = 0;
    l1d_bus.noallocate = 0;
    l1d_bus.rpbmt = 2'b00;
    l1d_bus.wpbmt = 2'b00;
    l1d_bus.ar_ptw = 1'b0;
    l1d_bus.ar_mshr = 1'b0;
    l1d_bus.ar_mshr_id = '0;
    l1d_bus.awvalid = 1'b0;
    l1d_bus.awaddr = '0;
    l1d_bus.wvalid = 1'b0;
    l1d_bus.wdata = '0;
    l1d_bus.wstrb = '0;
    l1d_bus.wzero = 0;

    csr_bcast.dmmu_en = 1'b0;
    cmu_bcast.flush_pipe = 1'b0;

    tick(4);
    reset = 1'b0;
    tick(1);
    check(l1d_bus.idle, "reset-empty D-side bus did not advertise idle");

    // A later high-priority L1D request must not replace an L1I request that
    // is already presented while the downstream AR channel is stalled.
    l1i_bus.arburst = 1'b1;
    submit_l1i(XLEN'('h8000_0800), 1'b0);
    l1i_bus.arburst = 1'b0;
    #1;
    check(
        mem.rd_req_valid && mem.rd_req_id == 4'd1
          && mem.rd_req_addr == XLEN'('h8000_0800)
          && mem.rd_req_size == 3'b010
          && mem.rd_req_len == 8'h01
          && mem.rd_req_burst == 2'b01,
        "stalled L1I request was not presented from the AR skid buffer");
    submit_l1d(XLEN'('h8000_0c00), 1'b0);
    #1;
    check(
        mem.rd_req_valid && mem.rd_req_id == 4'd1
          && mem.rd_req_addr == XLEN'('h8000_0800)
          && mem.rd_req_size == 3'b010
          && mem.rd_req_len == 8'h01
          && mem.rd_req_burst == 2'b01,
        "later L1D request replaced stalled L1I AR payload");
    tick(2);
    check(
        mem.rd_req_valid && mem.rd_req_id == 4'd1
          && mem.rd_req_addr == XLEN'('h8000_0800)
          && mem.rd_req_size == 3'b010
          && mem.rd_req_len == 8'h01
          && mem.rd_req_burst == 2'b01,
        "stalled L1I AR payload was not held stable");

    @(negedge clock);
    mem.rd_req_ready = 1'b1;
    expect_issue(4'd1, XLEN'('h8000_0800));
    expect_issue(4'd2, XLEN'('h8000_0c00));
    @(negedge clock);
    mem.rd_req_ready = 1'b0;
    drive_response(4'd2, XLEN'('h0c00_0c00));
    check(l1d_bus.rvalid, "held L1D request response was not routed");
    finish_response();

    // Transferring an L1D request into the skid buffer must not mark it
    // issued before the downstream handshake.  Ignore a matching stale
    // response while AR is stalled, then accept the real response normally.
    submit_l1d(XLEN'('h8000_0e00), 1'b0);
    @(posedge clock);
    #1;
    check(dut.l1d_slot_held && !dut.l1d_slot_issued,
          "L1D holding state was confused with a downstream AR handshake");
    drive_response(4'd2, XLEN'('hdead_0002));
    mem.rd_rsp_error = 1'b1;
    #1;
    check(!l1d_bus.ptw_rerr && !l1d_bus.rerr, "stale error reached an unissued L1D slot");
    check(!l1d_bus.rvalid && !l1d_bus.rlast,
          "unissued L1D slot accepted a stale matching-ID response");
    finish_response();
    check(dut.l1d_slot_busy && dut.l1d_slot_held && !dut.l1d_slot_issued,
          "stale response released the unissued L1D slot");
    check(!l1d_bus.idle, "stale response authorized IO fetch before D-side issue");

    @(negedge clock);
    mem.rd_req_ready = 1'b1;
    expect_issue(4'd2, XLEN'('h8000_0e00));
    @(negedge clock);
    mem.rd_req_ready = 1'b0;
    drive_response(4'd2, XLEN'('h0e00_0e00));
    check(l1d_bus.rvalid && l1d_bus.rlast, "L1D response was not routed after its AR handshake");
    finish_response();

    // Queue one request from each independent source while downstream stalls.
    submit_l1d(XLEN'('h8000_1000), 1'b0);
    submit_l1i(XLEN'('h8000_2000), 1'b0);
    submit_l1i(XLEN'('h8000_3000), 1'b1);

    @(negedge clock);
    mem.rd_req_ready = 1'b1;
    expect_issue(4'd2, XLEN'('h8000_1000));
    expect_issue(4'd1, XLEN'('h8000_2000));
    expect_issue(4'd3, XLEN'('h8000_3000));
    @(negedge clock);
    mem.rd_req_ready = 1'b0;

    // L1I and instruction PTW may complete before the older L1D request.
    drive_response(4'd3, XLEN'('h3333_3333));
    mem.rd_rsp_error = 1'b1;
    #1;
    check(l1i_bus.ptw_rerr && !l1i_bus.rerr,
          "instruction PTW error was dropped or routed as a cache error");
    check(l1i_bus.ptw_rvalid, "TLBI response was not routed to instruction PTW");
    check(!l1i_bus.rvalid && !l1d_bus.rvalid && !l1d_bus.ptw_rvalid,
          "TLBI response leaked to another read source");
    finish_response();

    drive_response(4'd1, XLEN'('h1111_1111));
    check(!l1i_bus.ptw_rerr, "cache response retained the previous PTW error");
    mem.rd_rsp_error = 1'b0;
    check(l1i_bus.rvalid, "L1I response was not routed");
    check(l1i_bus.rdata == XLEN'('h1111_1111), "L1I response data mismatch");
    check(!l1i_bus.ptw_rvalid && !l1d_bus.rvalid && !l1d_bus.ptw_rvalid,
          "L1I response leaked to another read source");
    finish_response();

    // A wrong TLBD response must neither reach L1D nor release its L1D slot.
    drive_response(4'd4, XLEN'('hdead_0004));
    check(!l1d_bus.rvalid && !l1d_bus.ptw_rvalid,
          "wrong-ID response leaked into pending L1D request");
    finish_response();
    check(!l1d_bus.rready, "wrong-ID response released pending L1D slot");
    check(!l1d_bus.idle, "wrong-ID response advertised D-side completion");

    drive_response(4'd2, XLEN'('h2222_2222));
    check(!l1d_bus.idle, "D-side idle rose before final response acceptance");
    check(l1d_bus.rvalid && l1d_bus.rlast, "L1D response was not routed");
    check(l1d_bus.rdata == XLEN'('h2222_2222), "L1D response data mismatch");
    check(!l1d_bus.ptw_rvalid && !l1i_bus.rvalid && !l1i_bus.ptw_rvalid,
          "L1D response leaked to another read source");
    finish_response();

    // Repeat with a data PTW slot and inject the normal-L1D ID first.
    #1;
    check(l1d_bus.idle, "completed D-side request did not release IO fetch drain");
    submit_l1d(XLEN'('h8000_4000), 1'b1);
    @(negedge clock);
    mem.rd_req_ready = 1'b1;
    expect_issue(4'd4, XLEN'('h8000_4000));
    @(negedge clock);
    mem.rd_req_ready = 1'b0;

    drive_response(4'd2, XLEN'('hdead_0002));
    mem.rd_rsp_error = 1'b1;
    #1;
    check(!l1d_bus.ptw_rerr && !l1d_bus.rerr, "wrong-ID error reached pending data PTW");
    check(!l1d_bus.rvalid && !l1d_bus.ptw_rvalid,
          "wrong-ID response leaked into pending TLBD request");
    finish_response();
    check(!l1d_bus.rready, "wrong-ID response released pending TLBD slot");
    check(!l1d_bus.idle, "wrong-ID response advertised data PTW completion");

    drive_response(4'd4, XLEN'('h4444_4444));
    mem.rd_rsp_error = 1'b1;
    #1;
    check(l1d_bus.ptw_rerr && !l1d_bus.rerr,
          "data PTW error dropped or routed as ordinary data error");
    check(!l1d_bus.idle, "D-side idle rose before PTW response acceptance");
    check(l1d_bus.ptw_rvalid, $sformatf(
          "TLBD response not routed busy=%b issued=%b ptw=%b rsp_id=%0d",
          dut.l1d_slot_busy,
          dut.l1d_slot_issued,
          dut.l1d_slot_ptw,
          mem.rd_rsp_id
          ));
    check(!l1d_bus.rvalid && !l1i_bus.rvalid && !l1i_bus.ptw_rvalid,
          "TLBD response leaked to another read source");
    finish_response();

    #1;
    check(l1d_bus.idle, "completed data PTW did not release IO fetch drain");
    check(!l1d_bus.ptw_rerr && !l1d_bus.rerr,
          "error without valid response leaked after data PTW drain");
    mem.rd_rsp_error = 1'b0;
    // A reset cancels an unissued skid entry, not an accepted external read.
    // Leave nonzero address/attributes behind and then capture a fresh request.
    l1d_bus.rpbmt = 2'b10;
    l1d_bus.noallocate = 1;
    l1d_bus.arlen = 3;
    submit_l1d(XLEN'('h8000_5000), 1'b0);
    tick(2);
    check(
        dut.rd_skid_valid && mem.rd_req_pbmt == 2'b10
          && mem.rd_req_noallocate && mem.rd_req_len == 3,
        "warm reset did not start with occupied skid payload");
    @(negedge clock);
    reset = 1;
    tick(2);
    check(!dut.rd_skid_valid && !mem.rd_req_valid && l1d_bus.idle,
          "reset exposed a stale skid request");
    @(negedge clock);
    reset = 0;
    l1d_bus.rpbmt = 0;
    l1d_bus.noallocate = 0;
    l1d_bus.arlen = 0;
    tick(2);
    check(!mem.rd_req_valid, "stale request reappeared after reset");
    submit_l1i((XLEN'(1) << (XLEN - 1)) | XLEN'('h6000), 1'b0);
    tick(2);
    check(
        mem.rd_req_valid && mem.rd_req_pbmt == 0 && !mem.rd_req_noallocate
          && mem.rd_req_size == 2 && mem.rd_req_len == 0 && mem.rd_req_burst == 0,
        "post-reset request retained stale skid attributes");
    @(negedge clock);
    mem.rd_req_ready = 1;
    expect_issue(4'd1, (XLEN'(1) << (XLEN - 1)) | XLEN'('h6000));
    @(negedge clock);
    mem.rd_req_ready = 0;
    tick(2);
    check(!mem.rd_req_valid, "post-reset skid replayed an accepted request");
    // Keep VALID and identity unchanged across warm reset: only captured
    // resets, so stale identity must neither suppress nor duplicate capture.
    for (int kind = 0; kind < 2; kind++) begin
      for (int trial = 0; trial < 2; trial++) begin
        @(negedge clock);
        reset = 1;
        l1i_bus.arvalid = 1;
        l1i_bus.araddr = XLEN'('h8000_7000);
        l1i_bus.ar_ptw = 1'(kind);
        tick(2);
        @(negedge clock);
        reset = 0;
        #1;
        wait_l1i_ready();
        check(l1i_bus.rready, "same-identity request was suppressed after reset");
        tick(1);
        check(dut.l1i_captured && !l1i_bus.rready, "held request captured twice");
        tick(3);
        check(!l1i_bus.rready && dut.l1i_q_cnt == 0 && dut.rd_skid_valid,
              "held same-identity request was duplicated behind skid");
      end
    end
    @(negedge clock);
    reset = 1;
    l1i_bus.arvalid = 0;
    tick(2);
    if (`RAPT_L1D_MSHRS > 0) begin
      @(negedge clock);
      reset = 0;
      mem.rd_req_ready = 0;
      l1d_bus.ar_mshr = 1;
      l1d_bus.ar_mshr_id = 0;
      l1d_bus.noallocate = 0;
      submit_l1d(XLEN'('h80008000), 0);
      l1d_bus.ar_mshr_id = 1;
      l1d_bus.noallocate = 1;
      submit_l1d(XLEN'('h80009000), 0);
      l1d_bus.noallocate = 0;
      mem.rd_req_ready = 1;
      #1;
      check(!mem.rd_req_noallocate, "MSHR acquire lost its inclusive allocation attribute");
      expect_issue(4'd8, XLEN'('h80008000));
      @(negedge clock);
      #1;
      check(mem.rd_req_noallocate, "MSHR attribute did not stay with its buffered owner");
      expect_issue(4'd9, XLEN'('h80009000));
      @(negedge clock);
      mem.rd_req_ready = 0;
      // A flush cannot drop issued bus owners; responses may return out of order.
      cmu_bcast.flush_pipe = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      drive_response(4'd9, XLEN'('h9999));
      check(l1d_bus.rvalid && l1d_bus.r_mshr && l1d_bus.r_mshr_id == 1,
            "MSHR 1 response ownership lost");
      finish_response();
      check(!l1d_bus.idle, "MSHR 0 still outstanding");
      drive_response(4'd8, XLEN'('h8888));
      check(l1d_bus.rvalid && l1d_bus.r_mshr && l1d_bus.r_mshr_id == 0,
            "MSHR 0 response ownership lost");
      finish_response();
      check(l1d_bus.idle, "MSHR bus did not drain");
    end
    // Return a real I refill while a cached walker word owns the same port.
    @(negedge clock);
    reset = 1;
    tick(2);
    @(negedge clock);
    reset = 0;
    mem.rd_req_ready = 0;
    submit_l1i(XLEN'('h80006000), 0);
    @(negedge clock);
    mem.rd_req_ready = 1;
    expect_issue(4'd1, XLEN'('h80006000));
    @(negedge clock);
    mem.rd_req_ready = 0;
    l1d_bus.iptw_hit = 1;
    l1d_bus.iptw_data = XLEN'('h5353);
    l1i_bus.araddr = XLEN'('h80008000);
    l1i_bus.ar_ptw = 1;
    l1i_bus.arvalid = 1;
    #1;
    wait_l1i_ready();
    check(l1i_bus.rready, "cached walker was not accepted");
    @(posedge clock);
    @(negedge clock);
    l1i_bus.arvalid = 0;
    l1d_bus.iptw_hit = 0;
    l1d_bus.iptw_data = 0;
    mem.rd_rsp_valid = 1;
    mem.rd_rsp_id = 1;
    mem.rd_rsp_last = 1;
    mem.rd_rsp_data = XLEN'('h4141);
    #1;
    check(l1i_bus.rvalid && !l1i_bus.ptw_rvalid && l1i_bus.rdata == XLEN'('h4141),
          "I refill lost its response beat to a resident PTE");
    finish_response();
    #1;
    check(
        l1i_bus.ptw_rvalid && !l1i_bus.rvalid && !l1i_bus.ptw_rerr
          && l1i_bus.rdata == XLEN'('h5353),
        "deferred PTE lost its captured word");
    tick(2);
    check(!l1i_bus.ptw_rvalid && !mem.rd_req_valid, "cached PTE was returned or issued twice");
    $display("PASS: bus read ownership and ID-interleaving checks passed");
    $finish;
  end
endmodule

// ---- tb_bus_l1d_rlast ----
module tb_bus_l1d_rlast;
  localparam int XLEN = 32;
  localparam int IdW  = 4;

  logic clock = 1'b0;
  logic reset = 1'b1;

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi ();
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) mem ();

  l1i_bus_if #(.XLEN(XLEN)) l1i_bus ();
  l1d_bus_if #(.XLEN(XLEN)) l1d_bus ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();

  rapt_bus #(
      .XLEN(XLEN)
  ) dut (
      .clock(clock),
      .mem(mem),
      .l1i_bus(l1i_bus),
      .l1d_bus(l1d_bus),
      .csr_bcast(csr_bcast),
      .cmu_bcast(cmu_bcast),
      .reset(reset)
  ,
      .coherent_ready(1'b1)
  );

  rapt_axi_master #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) adapter (
      .clock(clock),
      .reset(reset),
      .mem(mem),
      .axi(axi)
  ,
      .rd_req_cacheable(1'b0)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_bus_defaults.svh"
  // ---- inlined from tb_bus_write_scenario.svh ----
  task automatic run_bus_write_scenario;
    begin
      l1d_bus.awaddr = 32'h8000_2000;
      l1d_bus.wdata = 32'h1122_3344;
      l1d_bus.wstrb = 8'h0f;
      l1d_bus.wzero = 0;
      l1d_bus.awvalid = 1'b1;
      l1d_bus.wvalid = 1'b1;

      axi.awready = 1'b0;
      axi.wready = 1'b1;
      tick(1);
      #1;
      check(axi.awvalid, "AXI AW was not presented after write capture");
      check(axi.wvalid, "AXI W was not presented with AXI AW");
      check(axi.wdata == 32'h1122_3344, "AXI W data mismatch");
      check(axi.wstrb == 4'hf, "AXI W strobe mismatch");
      check(axi.wlast, "AXI WLAST must be asserted for the single-beat write");
      tick(1);

      repeat (3) begin
        #1;
        check(axi.awvalid, "AXI AW should remain valid while AWREADY is low");
        check(!axi.wvalid, "AXI W should drop after its independent handshake");
        check(!l1d_bus.wready, "L1D write must not complete before B response");
        tick(1);
      end

      axi.awready = 1'b1;
      #1;
      check(axi.awvalid, "AXI AW disappeared before handshake");
      check(!axi.wvalid, "AXI W unexpectedly repeated after its handshake");
      tick(1);

      axi.awready = 1'b0;
      #1;
      check(!axi.wvalid, "AXI W should drop after W handshake");
      check(axi.bready, "AXI BREADY should assert after W handshake");
      check(!l1d_bus.wready, "L1D write completed before BVALID");

      axi.bvalid = 1'b1;
      axi.bid = 4'd2;
      axi.bresp = 2'b00;
      #1;
      check(l1d_bus.wready, "L1D write did not complete on B response");
      check(!l1d_bus.werr, "L1D write unexpectedly flagged an error");
      tick(1);

      l1d_bus.awvalid = 1'b0;
      l1d_bus.wvalid = 1'b0;
      axi.bvalid = 1'b0;
      #1;
      check(!axi.bready, "AXI BREADY did not drop after B response");

      l1d_bus.awaddr = 32'h8000_2004;
      l1d_bus.wdata = 32'hc4aa_4680;
      l1d_bus.wstrb = 8'h0f;
      l1d_bus.wzero = 0;
      l1d_bus.awvalid = 1'b1;
      l1d_bus.wvalid = 1'b1;
      axi.awready = 1'b1;
      axi.wready = 1'b0;
      tick(1);
      #1;
      check(axi.awvalid, "second AXI AW was not presented");
      check(axi.wvalid, "second AXI W was not presented");
      check(axi.awaddr == 32'h8000_2004, "second AXI AW reused the first address");
      check(axi.wdata == 32'hc4aa_4680, "second AXI W reused the first data");
      tick(1);

      axi.awready = 1'b0;
      repeat (3) begin
        #1;
        check(!axi.awvalid, "second AXI AW repeated after handshake");
        check(axi.wvalid, "second AXI W disappeared while WREADY was low");
        check(axi.wdata == 32'hc4aa_4680, "second AXI W changed under backpressure");
        check(!l1d_bus.wready, "second L1D write completed before W/B handshakes");
        tick(1);
      end

      axi.wready = 1'b1;
      tick(1);
      axi.wready = 1'b0;
      axi.bvalid = 1'b1;
      #1;
      check(l1d_bus.wready, "second L1D write did not complete on B response");
      check(!l1d_bus.werr, "second L1D write unexpectedly flagged an error");
      tick(1);

      l1d_bus.awvalid = 1'b0;
      l1d_bus.wvalid = 1'b0;
      axi.bvalid = 1'b0;
    end
  endtask

  task automatic wait_for_ar;
    bit found;
    begin
      found = 1'b0;
      for (int wait_cycle = 0; wait_cycle < 16; wait_cycle++) begin
        if (axi.arvalid && axi.arid == 4'd2 && axi.araddr == 32'h8000_1000) begin
          found = 1'b1;
          wait_cycle = 16;
        end else begin
          tick(1);
        end
      end
      if (!found) fail("L1D read did not reach AXI AR channel");
    end
  endtask

  initial begin
    init_bus_inputs();
    tick(4);
    reset = 1'b0;
    tick(1);

    l1d_bus.araddr = 32'h8000_1000;
    l1d_bus.rstrb = 8'h0f;
    l1d_bus.arlen = 0;
    l1d_bus.noallocate = 0;
    l1d_bus.rpbmt = 2'b00;
    l1d_bus.wpbmt = 2'b00;
    l1d_bus.arvalid = 1'b1;
    #1;
    check(l1d_bus.rready, "L1D request was not captured");
    tick(1);
    l1d_bus.arvalid = 1'b0;

    wait_for_ar();
    axi.arready = 1'b1;
    tick(1);
    axi.arready = 1'b0;

    axi.rid = 4'd2;
    axi.rdata = 32'hcafe_babe;
    axi.rresp = 2'b00;
    axi.rlast = 1'b1;
    axi.rvalid = 1'b1;
    #1;

    check(l1d_bus.rvalid, "L1D response valid was not forwarded");
    check(l1d_bus.rlast, "L1D response last was not forwarded");
    check(l1d_bus.rdata == 32'hcafe_babe, "L1D response data mismatch");
    check(!l1d_bus.rerr, "L1D response unexpectedly flagged error");
    tick(1);
    $display("PASS: rapt_bus L1D rlast xsim checks passed");

    reset = 1'b1;
    init_bus_inputs();
    tick(2);
    reset = 1'b0;
    tick(1);

    run_bus_write_scenario();

    $display("PASS: rapt_bus independent AW/W and back-to-back write checks passed");
    $finish;
  end
endmodule

// ---- tb_bus_pbmt ----
module tb_bus_pbmt;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW  = 4;

  logic clock = 1'b0;
  logic reset = 1'b1;

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi ();
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) mem ();

  l1i_bus_if #(.XLEN(XLEN)) l1i_bus ();
  l1d_bus_if #(.XLEN(XLEN)) l1d_bus ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();
  logic rd_req_cacheable;
  assign l1d_bus.iptw_hit = 1'b0;
  assign l1d_bus.iptw_data = '0;
  assign l1d_bus.store_turn = 1'b0;

  rapt_bus #(
      .XLEN(XLEN)
  ) dut (
      .clock(clock),
      .mem(mem),
      .rd_req_cacheable(rd_req_cacheable),
      .l1i_bus(l1i_bus),
      .l1d_bus(l1d_bus),
      .csr_bcast(csr_bcast),
      .cmu_bcast(cmu_bcast),
      .reset(reset)
  ,
      .coherent_ready(1'b1)
  );

  rapt_axi_master #(
      .XLEN(XLEN),
      .ID_W(IdW),
      .USE_CARRIED_READ_CACHEABLE(1'b1)
  ) adapter (
      .clock(clock),
      .reset(reset),
      .mem(mem),
      .rd_req_cacheable(rd_req_cacheable),
      .axi(axi)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_bus_defaults.svh"
  task automatic read_case(input bit instruction, input bit ptw, input int attr,
                           input bit noallocate = 0, input logic [XLEN-1:0] address = 'h80000000);
    logic [3:0] expected, owner;
    logic [XLEN-1:0] line_first, line_last;
    bit ptw_non_pmem;
    line_first = address & ~XLEN'(`RAPT_CACHE_LINE_BYTES - 1);
    line_last = address | XLEN'(`RAPT_CACHE_LINE_BYTES - 1);
    ptw_non_pmem = ptw && !(rapt_pkg::addr_in_pmem(line_first)
        && rapt_pkg::addr_in_pmem(line_last));
    expected = (ptw || attr == 0 ? (rapt_pkg::addr_cacheable(address) ? 4'hf : 4'h0)
        : attr == 1 ? 4'h2 : 4'h0)
        & (ptw_non_pmem || noallocate ? 4'h3 : 4'hf);
    l1i_bus.noallocate=noallocate;
    l1d_bus.noallocate=noallocate;
    owner = instruction ? (ptw ? 3 : 1) : (ptw ? 4 : 2);
    axi.arready = 0;
    if (instruction) begin
      l1i_bus.araddr = address;
      l1i_bus.rpbmt = 2'(attr);
      l1i_bus.ar_ptw = ptw;
      l1i_bus.arvalid = 1;
    end else begin
      l1d_bus.araddr = address;
      l1d_bus.rpbmt = 2'(attr);
      l1d_bus.ar_ptw = ptw;
      l1d_bus.arvalid = 1;
    end
    #1;
    // A PTW coherence request registers its address before accepting the read.
    // Hold the payload until the bus reports the actual capture handshake.
    for (
        int wait_cycles = 0;
        wait_cycles < 64 && !(instruction ? l1i_bus.rready : l1d_bus.rready);
        wait_cycles++
    )
      tick(1);
    check(instruction ? l1i_bus.rready : l1d_bus.rready, "read slot not accepted");
    tick(1);
    l1i_bus.arvalid = 0;
    l1d_bus.arvalid = 0;
    l1i_bus.rpbmt = 3;
    l1i_bus.noallocate=!noallocate;
    l1d_bus.noallocate=!noallocate;
    l1d_bus.rpbmt = 3;
    tick(2);
    repeat (5) begin
      check(axi.arvalid && axi.arcache == expected && axi.arid == owner && axi.araddr == address,
            "read skid lost attribute or owner");
      tick(1);
    end
    axi.arready = 1;
    tick(1);
    axi.arready = 0;
    axi.rid = owner;
    axi.rlast = 1;
    axi.rvalid = 1;
    #1;
    check(
        instruction ? (ptw ? l1i_bus.ptw_rvalid : l1i_bus.rvalid)
                       : (ptw ? l1d_bus.ptw_rvalid : l1d_bus.rvalid),
        "response owner lost");
    tick(1);
    axi.rvalid = 0;
    tick(2);
  endtask
  task automatic write_case(input int attr, input bit data_first);
    logic [3:0] expected;
    // The BOOM-layout L2 accepts bufferable cacheable writes; other presets
    // retain a final-destination response for this store owner.
`ifdef RAPT_L2_STORE_WRITEBACK
    expected = attr == 0 ? 4'hf : attr == 1 ? 4'h2 : 4'h0;
`else
    expected = attr == 0 ? 4'he : attr == 1 ? 4'h2 : 4'h0;
`endif
    l1d_bus.awaddr = 'h80000000;
    l1d_bus.wdata = 'h12345678;
    l1d_bus.wstrb = 8'h0f;
    l1d_bus.wzero = 0;
    l1d_bus.wpbmt = 2'(attr);
    l1d_bus.awvalid = 1;
    l1d_bus.wvalid = 1;
    tick(1);
    repeat (5) begin
      check(axi.awvalid && axi.awcache == expected && axi.awaddr == 'h80000000,
            "write attribute not captured or unstable under backpressure");
      check(!l1d_bus.wready, "write completed before downstream B");
      check(!l1d_bus.idle, "bus advertised idle while an older write awaited B");
      tick(1);
    end
    if (data_first) axi.wready = 1;
    else axi.awready = 1;
    tick(1);
    axi.wready = 0;
    axi.awready = 0;
    repeat (3) begin
      check(!l1d_bus.wready, "partial AW/W handshake completed store");
      check(!l1d_bus.idle, "partial AW/W handshake advertised memory idle");
      check(axi.awcache == expected, "AW/W split lost attribute");
      tick(1);
    end
    if (data_first) axi.awready = 1;
    else axi.wready = 1;
    tick(1);
    axi.wready = 0;
    axi.awready = 0;
    tick(3);
    axi.bid = 2;
    axi.bvalid = 1;
    #1;
    check(l1d_bus.wready, "downstream B did not complete store");
    tick(1);
    axi.bvalid = 0;
    l1d_bus.awvalid = 0;
    l1d_bus.wvalid = 0;
    tick(2);
  endtask
  task automatic concurrent_reads;
    axi.arready = 0;
    l1i_bus.araddr = 'h80001000;
    l1i_bus.ar_ptw = 0;
    l1i_bus.rpbmt = 2;
    l1i_bus.noallocate = 0;
    l1i_bus.arvalid = 1;
    tick(1);
    l1i_bus.arvalid = 0;
    tick(2);
    l1d_bus.araddr = 'h80002000;
    l1d_bus.ar_ptw = 0;
    l1d_bus.ar_mshr = 1'b0;
    l1d_bus.ar_mshr_id = '0;
    l1d_bus.rpbmt = 1;
    l1d_bus.arvalid = 1;
    tick(1);
    l1d_bus.arvalid = 0;
    tick(3);
    check(axi.arvalid && axi.arid == 1 && axi.arcache == 0,
          "younger L1D replaced stalled I-side attributes");
    axi.arready = 1;
    tick(1);
    check(axi.arvalid && axi.arid == 2 && axi.arcache == 2,
          "second read inherited first request attributes");
    tick(1);
    axi.arready = 0;
    // Different IDs may return out of order.
    axi.rlast = 1;
    axi.rvalid = 1;
    axi.rid = 2;
    #1;
    check(l1d_bus.rvalid && !l1i_bus.rvalid, "reverse response lost D owner");
    tick(1);
    axi.rid = 1;
    #1;
    check(l1i_bus.rvalid && !l1d_bus.rvalid, "reverse response lost I owner");
    tick(1);
    axi.rvalid = 0;
    tick(2);
  endtask
  initial begin
    init_bus_inputs();
    tick(4);
    reset = 0;
    tick(1);
    concurrent_reads();
    for (int attr = 0; attr < 3; attr++) begin
      read_case(0, 0, attr);
      read_case(1, 0, attr);
      read_case(0, 0, attr, 1);
      read_case(1, 0, attr, 1);
      write_case(attr, 0);
      write_case(attr, 1);
    end
    read_case(0, 1, 2);
    read_case(1, 1, 2);
    read_case(0, 1, 2, 1);
    read_case(0, 1, 2, 0, 'h20000000);
    read_case(0, 0, 0, 0, 'h10000000);
    $display("PASS: bus/AXI PBMT ownership, skid holding, AW/W backpressure and PTW PMA override");
    $finish;
  end
endmodule

// ---- tb_half_axi_write ----
module tb_half_axi_write;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW  = 4;

  logic clock = 1'b0;
  logic reset = 1'b1;

  axi4_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) axi ();
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) mem ();

  l1i_bus_if #(.XLEN(XLEN)) l1i_bus ();
  l1d_bus_if #(.XLEN(XLEN)) l1d_bus ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();

  rapt_bus #(
      .XLEN(XLEN)
  ) dut (
      .clock(clock),
      .mem(mem),
      .l1i_bus(l1i_bus),
      .l1d_bus(l1d_bus),
      .csr_bcast(csr_bcast),
      .cmu_bcast(cmu_bcast),
      .reset(reset)
  ,
      .coherent_ready(1'b1)
  );

  rapt_axi_master #(
      .XLEN(XLEN),
      .ID_W(IdW)
  ) adapter (
      .clock(clock),
      .reset(reset),
      .mem(mem),
      .axi(axi)
  ,
      .rd_req_cacheable(1'b0)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_bus_defaults.svh"
  localparam int Bytes = XLEN / 8;
  int aw_count, w_count, b_count, total = 0;
  logic [XLEN-1:0] expected_addr, expected_data;
  logic [Bytes-1:0] expected_mask;
  always @(posedge clock) begin
    if (reset) begin
      aw_count<=0;
      w_count<=0;
      b_count<=0;
    end else begin
      if (axi.awvalid)
        check(axi.awaddr == expected_addr && axi.awsize == 1 && axi.awlen == 0 && axi.awid == 2,
              "half AW address/size/length/owner changed");
      if (axi.wvalid)
        check(axi.wdata == expected_data && axi.wstrb == expected_mask && axi.wlast,
              "half W payload/mask/last changed under backpressure");
      if (axi.awvalid && axi.awready) aw_count <= aw_count + 1;
      if (axi.wvalid && axi.wready) w_count <= w_count + 1;
      if (axi.bvalid && axi.bready) begin
        b_count<=b_count+1;
        total<=total+1;
      end
    end
  end
  initial begin
    for (int offset = 0; offset < Bytes; offset += 2)
    for (int order = 0; order < 3; order++)
    for (int late = 0; late < 2; late++)
    for (int response = 0; response < 3; response++) begin
      reset = 1;
      init_bus_inputs();
      expected_addr=XLEN'('h80002000)+XLEN'(offset);
      expected_data=XLEN'('h55aa)<<(8*offset);
      expected_mask=Bytes'(3)<<offset;
      tick(4);
      reset = 0;
      tick(1);
      l1d_bus.awaddr=expected_addr;
      l1d_bus.wdata=XLEN'('h55aa);
      l1d_bus.wstrb=3;
      l1d_bus.wzero = 0;
      l1d_bus.awvalid=1;
      l1d_bus.wvalid=1;
      for (int c = 0; c < 128 && (aw_count == 0 || w_count == 0); c++) begin
        axi.awready=c>=(order==0 ? 0 : order==1 ? 7 : 63);
        axi.wready=c>=(order==0 ? 7 : order==1 ? 0 : 63);
        #1;
        check(!l1d_bus.wready, "store completed before B response");
        tick(1);
      end
      check(aw_count == 1 && w_count == 1, "AW/W missing or repeated");
      axi.awready=0;
      axi.wready=0;
      repeat (late ? 7 : 0) begin
        check(!l1d_bus.wready && !axi.awvalid && !axi.wvalid,
              "write replayed or completed during delayed B");
        tick(1);
      end
      axi.bid=2;
      axi.bresp=response==0 ? 2'b00 : response==1 ? 2'b10 : 2'b11;
      axi.bvalid=1;
      #1;
      check(l1d_bus.wready && l1d_bus.werr == (response != 0), "B result not propagated to owner");
      tick(1);
      axi.bvalid=0;
      l1d_bus.awvalid=0;
      l1d_bus.wvalid=0;
      tick(4);
      check(aw_count == 1 && w_count == 1 && b_count == 1, "duplicate write/response handshake");
    end
    check(total == Bytes * 9, "incomplete half AXI transaction coverage");
    $display("PASS: half bus/AXI XLEN=%0d transactions=%0d", XLEN, total);
    $finish;
  end
endmodule

// ---- tb_axi_r_buffer ----
module tb_axi_r_buffer;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0;
  logic reset = 1;
  axi4_if #(.XLEN(XLEN)) upstream ();
  axi4_if #(.XLEN(XLEN)) downstream ();
  rapt_axi_r_buffer #(
      .XLEN(XLEN)
  ) dut (
      .clock,
      .reset,
      .upstream,
      .downstream
  );
  always #5 clock = ~clock;

  task automatic check_beat(input logic [3:0] id, input logic [XLEN-1:0] data,
                            input logic [1:0] resp, input logic last);
    if (!upstream.rvalid || upstream.rid != id || upstream.rdata != data
        || upstream.rresp != resp || upstream.rlast != last)
      $fatal(1, "buffered R beat changed or arrived out of order");
  endtask

  task automatic check_b(input logic [3:0] id, input logic [1:0] resp);
    if (!upstream.bvalid || upstream.bid != id || upstream.bresp != resp)
      $fatal(1, "buffered B response changed or arrived out of order");
  endtask

  initial begin
    upstream.rready = 0;
    downstream.rvalid = 0;
    downstream.rid = '0;
    downstream.rdata = '0;
    downstream.rresp = '0;
    downstream.rlast = 0;
    upstream.araddr = XLEN'('h80000100);
    upstream.arid = 4'h7;
    upstream.arlen = 8'h3;
    upstream.arsize = 3'd2;
    upstream.arburst = 2'b01;
    upstream.arcache = 4'hf;
    upstream.arvalid = 1;
    downstream.arready = 1;
    upstream.awaddr = XLEN'('h80000200);
    upstream.awid = 4'h8;
    upstream.awlen = 0;
    upstream.awsize = 3'd2;
    upstream.awburst = 2'b01;
    upstream.awcache = 4'hf;
    upstream.awvalid = 1;
    downstream.awready = 1;
    upstream.wdata = XLEN'('h12345678);
    upstream.wstrb = '1;
    upstream.wlast = 1;
    upstream.wvalid = 1;
    downstream.wready = 1;
    downstream.bid = 4'h8;
    downstream.bresp = 2'b10;
    downstream.bvalid = 1;
    upstream.bready = 0;

    repeat (2) @(negedge clock);
    reset = 0;
    #1;
    if (!downstream.rready || upstream.rvalid) $fatal(1, "empty R buffer state");
    if (!upstream.arready || downstream.araddr != upstream.araddr
        || downstream.arid != upstream.arid || downstream.arlen != upstream.arlen
        || downstream.arsize != upstream.arsize || downstream.arburst != upstream.arburst
        || downstream.arcache != upstream.arcache || !downstream.arvalid)
      $fatal(1, "AR channel did not pass through");
    if (!upstream.awready || downstream.awaddr != upstream.awaddr
        || downstream.awid != upstream.awid || downstream.awcache != upstream.awcache
        || !downstream.awvalid || !upstream.wready || downstream.wdata != upstream.wdata
        || downstream.wstrb != upstream.wstrb || !downstream.wlast || !downstream.wvalid)
      $fatal(1, "AW/W channels did not pass through");
    if (upstream.bvalid || !downstream.bready) $fatal(1, "empty B buffer state");

    downstream.rvalid = 1;
    downstream.rid = 4'h1;
    downstream.rdata = XLEN'('h11);
    downstream.rresp = 2'b00;
    downstream.rlast = 0;
    @(negedge clock);
    check_beat(4'h1, XLEN'('h11), 2'b00, 0);
    check_b(4'h8, 2'b10);
    downstream.bid = 4'h2;
    downstream.bresp = 2'b00;
    downstream.rid = 4'h2;
    downstream.rdata = XLEN'('h22);
    downstream.rresp = 2'b10;
    downstream.rlast = 1;
    @(negedge clock);
    check_beat(4'h1, XLEN'('h11), 2'b00, 0);
    if (downstream.rready) $fatal(1, "full R buffer did not backpressure memory");
    if (downstream.bready) $fatal(1, "full B buffer did not backpressure memory");
    downstream.bid = 4'h9;
    downstream.bresp = 2'b11;
    downstream.rid = 4'h3;
    downstream.rdata = XLEN'('h33);
    downstream.rresp = 2'b01;
    downstream.rlast = 1;
    @(negedge clock);
    check_beat(4'h1, XLEN'('h11), 2'b00, 0);
    check_b(4'h8, 2'b10);
    upstream.bready = 1;
    upstream.rready = 1;
    @(negedge clock);
    check_b(4'h2, 2'b00);
    if (!downstream.bready) $fatal(1, "B buffer did not reopen after pop");
    check_beat(4'h2, XLEN'('h22), 2'b10, 1);
    if (!downstream.rready) $fatal(1, "R buffer did not reopen after pop");
    @(negedge clock);
    check_b(4'h9, 2'b11);
    downstream.bvalid = 0;
    check_beat(4'h3, XLEN'('h33), 2'b01, 1);
    downstream.rvalid = 0;
    @(negedge clock);
    if (upstream.rvalid || !downstream.rready) $fatal(1, "R buffer did not drain");

    if (upstream.bvalid || !downstream.bready) $fatal(1, "B buffer did not drain");

    // After the first registered beat, a ready consumer receives one beat
    // per clock, including alternating AXI IDs and a final error response.
    for (int beat = 0; beat < 8; beat++) begin
      downstream.rvalid = 1;
      downstream.rid = 4'(beat & 1);
      downstream.rdata = XLEN'('h100 + beat);
      downstream.rresp = beat == 7 ? 2'b10 : 2'b00;
      downstream.rlast = beat == 7;
      if (!downstream.rready) $fatal(1, "streaming R buffer lost capacity");
      @(negedge clock);
      check_beat(4'(beat & 1), XLEN'('h100 + beat), beat == 7 ? 2'b10 : 2'b00, beat == 7);
    end
    downstream.rvalid = 0;
    @(negedge clock);
    if (upstream.rvalid) $fatal(1, "streaming R buffer left an extra beat");
    // Reset a full B FIFO while R stays idle.
    upstream.bready = 0;
    downstream.bvalid = 1;
    downstream.bid = 4'ha;
    downstream.bresp = 2'b01;
    repeat (2) @(negedge clock);
    check_b(4'ha, 2'b01);
    if (downstream.bready || !downstream.rready) $fatal(1, "independent response occupancy");
    reset = 1;
    @(negedge clock);
    if (downstream.bready || upstream.bvalid) $fatal(1, "B reset did not flush queued responses");
    downstream.bvalid = 0;
    reset = 0;
    #1;
    if (!downstream.bready || upstream.bvalid) $fatal(1, "B buffer did not reopen after reset");
    $display("PASS: two-entry AXI R/B buffers RV%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_axi_write_lanes ----
// Right-aligned internal store masks must become legal AXI byte lanes even
// when an unaligned narrow store straddles its nominal size boundary. An
// unaligned load must request all its lanes by the same rule.
module tb_axi_write_lanes;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam int MaxSize = $clog2(Bytes);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(4)
  ) mem ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(4)
  ) axi ();
  rapt_axi_master #(
      .XLEN(XLEN)
  ) dut (
      .clock,
      .reset,
      .mem,
      .axi,
      .rd_req_cacheable(1'b0)
  );
  int cases = 0;

  task automatic tick;
    @(posedge clock);
    #1;
  endtask
  task automatic check(input bit ok, input string why);
    if (!ok) $fatal(1, "%s (case %0d)", why, cases);
  endtask

  // Slaves may take the W beats of a line before its address, or only part of
  // them. AW must hold the line address in the meantime.
  task automatic line_case(input int beats_before_aw);
    localparam int Beats = 64 / Bytes;
    int sent, w_seen;
    bit aw_seen;
    sent = 0;
    w_seen = 0;
    aw_seen = 0;
    check(mem.wr_req_ready, "previous write not drained");
    mem.wr_req_line = 1;
    mem.wr_req_zero = 0;
    mem.wr_req_id = 3;
    mem.wr_req_size = 3'(MaxSize);
    mem.wr_req_strb = '1;
    for (int cycle = 0; !aw_seen || w_seen < Beats; cycle++) begin
      check(cycle < 200, "line AW/W stalled indefinitely");
      @(negedge clock);
      mem.wr_req_valid = sent < Beats && cycle % 5 != 3;
      mem.wr_req_addr = XLEN'('h80000040 + sent * Bytes);
      mem.wr_req_data = XLEN'('h5a0000 + sent);
      axi.awready = w_seen >= beats_before_aw;
      axi.wready = cycle % 3 != 0 && (aw_seen || w_seen < beats_before_aw);
      #1;
      if (axi.awvalid) begin
        check(!aw_seen, "duplicated line AW");
        check(axi.awaddr == XLEN'('h80000040) && axi.awsize == 3'(MaxSize) && axi.awid == 3
              && axi.awlen == 8'(Beats - 1) && axi.awburst == 1, "line AW changed");
      end
      if (axi.wvalid)
        check(axi.wdata == XLEN'('h5a0000 + w_seen) && axi.wstrb == '1
              && axi.wlast == (w_seen == Beats - 1), "line W beat changed");
      if (mem.wr_req_valid && mem.wr_req_ready) sent++;
      if (axi.awvalid && axi.awready) aw_seen = 1;
      if (axi.wvalid && axi.wready) w_seen++;
      tick();
    end
    mem.wr_req_valid = 0;
    mem.wr_req_line = 0;
    axi.awready = 0;
    axi.wready = 0;
    axi.bid = 3;
    axi.bresp = 0;
    axi.bvalid = 1;
    #1;
    check(mem.wr_rsp_valid && mem.wr_rsp_id == 3 && !mem.wr_rsp_error, "line B lost");
    tick();
    axi.bvalid = 0;
    check(mem.wr_req_ready, "line B did not release write capacity");
    cases++;
  endtask

  task automatic write_case(input int offset, input int mask, input int size, input int ordering,
                            input bit zero_line = 0);
    logic [XLEN-1:0] address, data, expected_data;
    logic [Bytes-1:0] expected_mask;
    bit aw_seen;
    int w_seen, beats, expected_size, last_lane, limit_lane;
    address = XLEN'('h80000040 + offset);
    data = XLEN'('ha47f5a3510ebc6a1);
    expected_mask = zero_line ? '1 : Bytes'(mask << offset);
    expected_data = zero_line ? '0 : data << (offset*8);
    beats = zero_line ? 64/Bytes : 1;
    expected_size = zero_line ? MaxSize : size;
    // Independent arithmetic oracle: choose the first natural size window
    // whose exclusive upper bound contains every asserted physical lane.
    last_lane = offset;
    for (int lane = 0; lane < Bytes; lane++) if (expected_mask[lane]) last_lane = lane;
    if (!zero_line)
      while ((((offset / (1 << expected_size)) + 1) * (1 << expected_size)) <= last_lane)
        expected_size++;
    check(expected_size <= MaxSize, "test generated a cross-word request");
    check(mem.wr_req_ready, "previous write not drained");
    mem.wr_req_valid = 1;
    mem.wr_req_id = 3;
    mem.wr_req_addr = address;
    mem.wr_req_size = 3'(size);
    mem.wr_req_strb = Bytes'(mask);
    mem.wr_req_data = data;
    mem.wr_req_zero = zero_line;
    mem.wr_req_pbmt = 0;
    tick();
    mem.wr_req_valid = 0;
    // Accepted payload must not follow the next request while AW/W stall.
    mem.wr_req_addr = '1;
    mem.wr_req_size = 0;
    mem.wr_req_strb = 0;
    mem.wr_req_data = ~data;
    aw_seen = 0;
    w_seen = 0;
    for (int cycle = 0; !aw_seen || w_seen < beats; cycle++) begin
      check(cycle < 100, "AW/W stalled indefinitely");
      @(negedge clock);
      axi.awready = cycle >= (ordering == 1 ? 4 : 1);
      axi.wready = cycle >= (ordering == 0 ? 4 : 1) && cycle%3 != 0;
      #1;
      check(!mem.wr_req_ready, "accepted a second outstanding write");
      if (axi.awvalid) begin
        check(!aw_seen, "duplicated AW");
        check(axi.awaddr == (zero_line ? address & ~XLEN'(63) : address), "AWADDR changed");
        check(axi.awsize == 3'(expected_size), "AWSIZE does not minimally cover lanes");
        check(axi.awid == 3 && axi.awlen == 8'(beats - 1), "AW identity/length changed");
        check(axi.awburst == (zero_line ? 1 : 0), "AWBURST changed");
        if (axi.awready) aw_seen = 1;
      end
      if (axi.wvalid) begin
        check(axi.wdata == expected_data && axi.wstrb == expected_mask, "write payload changed");
        check(axi.wlast == (w_seen == beats - 1), "WLAST changed");
        limit_lane = zero_line ? Bytes
            : ((offset / (1 << int'(axi.awsize))) + 1) * (1 << int'(axi.awsize));
        for (int lane = 0; lane < Bytes; lane++)
        if (axi.wstrb[lane])
          check(zero_line || (lane >= offset && lane < limit_lane),
                "WSTRB outside the declared AXI transfer span");
        if (axi.wready) w_seen++;
      end
      tick();
    end
    axi.awready = 0;
    axi.wready = 0;
    axi.bid = 3;
    axi.bresp = ordering == 2 ? 2 : 0;
    axi.bvalid = 1;
    mem.wr_rsp_ready = 0;
    repeat (2) begin
      #1;
      check(mem.wr_rsp_valid && !axi.bready, "B backpressure changed");
      check(mem.wr_rsp_id == 3 && mem.wr_rsp_error == (ordering == 2), "B identity/error lost");
      tick();
    end
    mem.wr_rsp_ready = 1;
    tick();
    axi.bvalid = 0;
    check(mem.wr_req_ready, "B handshake did not release write capacity");
    cases++;
  endtask

  task automatic read_case(input int offset, input int size);
    int expected_size;
    expected_size = size;
    while (((offset / (1 << expected_size)) + 1) * (1 << expected_size) < offset + (1 << size))
      expected_size++;
    mem.rd_req_valid = 1;
    mem.rd_req_addr = XLEN'('h80000040 + offset);
    mem.rd_req_size = 3'(size);
    mem.rd_req_pbmt = 1;
    #1;
    check(axi.arvalid && axi.araddr == mem.rd_req_addr && axi.arlen == 0, "AR request changed");
    check(axi.arsize == 3'(expected_size), "ARSIZE does not minimally cover lanes");
    tick();
    mem.rd_req_valid = 0;
    axi.rvalid = 1;
    axi.rlast = 1;
    tick();
    axi.rvalid = 0;
    cases++;
  endtask

  initial begin
    mem.rd_req_valid=0;
    mem.rd_req_id=0;
    mem.rd_req_addr=0;
    mem.rd_req_size=0;
    mem.rd_req_len=0;
    mem.rd_req_burst=0;
    mem.rd_req_pbmt=0;
    mem.rd_req_noallocate=0;
    mem.rd_rsp_ready=1;
    mem.wr_req_valid=0;
    mem.wr_req_id=0;
    mem.wr_req_addr=0;
    mem.wr_req_size=0;
    mem.wr_req_strb=0;
    mem.wr_req_data=0;
    mem.wr_req_zero=0;
    mem.wr_req_pbmt=0;
    mem.wr_rsp_ready=1;
    axi.arready=1;
    axi.rvalid=0;
    axi.rid=0;
    axi.rdata=0;
    axi.rresp=0;
    axi.rlast=0;
    axi.awready=0;
    axi.wready=0;
    axi.bvalid=0;
    axi.bid=0;
    axi.bresp=0;
    repeat (3) tick();
    reset = 0;
    tick();
    for (int beats = 0; beats <= 64 / Bytes; beats++) line_case(beats);
    for (int offset = 0; offset < Bytes; offset++)
    for (int mask = 1; mask < (1 << (Bytes - offset)); mask++)
    for (int ordering = 0; ordering < 3; ordering++)
    write_case(offset, mask, mask == 1 ? 0 : mask == 3 ? 1 : mask < 16 ? 2 : 3, ordering);
    // Requested full-width sparse writes must never be narrowed. Zero-line
    // bursts keep their address alignment, beat count, all-byte strobes and B.
    for (int ordering = 0; ordering < 3; ordering++) begin
      write_case(0, 1, MaxSize, ordering);
      write_case(3, 0, 0, ordering, 1);
    end
    for (int size = 0; size <= MaxSize; size++)
    for (int offset = 0; offset + (1 << size) <= Bytes; offset++) read_case(offset, size);
    $display("PASS: AXI write lanes XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "write-lane watchdog");
  end
endmodule

// ---- tb_addr_classification ----
module tb_addr_classification;
  import rapt_pkg::*;
  logic clock = 1'b0;

  `include "tb_common.svh"

  initial begin
`ifdef RAPT_RV64
    check(addr_cacheable(64'h0000_0000_8014_572c),
          "zero-extended RV64 PMEM address was not cacheable");
    check(addr_cacheable(64'hffff_ffff_8014_572c),
          "sign-extended RV64 PMEM address was not cacheable");
    check(addr_mapped(64'h0000_0000_1000_0000), "zero-extended RV64 UART address was not mapped");
    check(addr_mmio(64'hffff_ffff_1100_1800),
          "sign-extended RV64 LiteX UART address was not classified as MMIO");

    check(!addr_cacheable(64'h0000_0002_8014_572c),
          "malformed RV64 upper bits aliased into cacheable PMEM");
    check(!addr_mapped(64'h0000_0002_8014_572c),
          "malformed RV64 upper bits aliased into the physical map");
    check(!addr_mmio(64'h0000_0002_1100_1800), "malformed RV64 upper bits aliased into MMIO");
`else
    check(addr_cacheable(32'h8014_572c), "RV32 PMEM address was not cacheable");
    check(addr_mapped(32'h1000_0000), "RV32 UART address was not mapped");
    check(addr_mmio(32'h1100_1800), "RV32 LiteX UART was not classified as MMIO");
`endif

    check(!addr_mmio(XLENPkg'('h10011000)) && !addr_mmio(XLENPkg'('h10011fff)) && !addr_mmio(
          XLENPkg'('h10012000)), "retired timer window must not bypass difftest");

    check(addr_mapped(XLENPkg'('h0f000000)) && addr_mapped(XLENPkg'('h0f001fff)),
          "implemented 8 KiB SRAM must remain mapped");
    for (int offset = 0; offset < 3; offset++) begin
      automatic logic [XLENPkg-1:0] addr;
      addr=offset==0 ? XLENPkg'('h0f002000)
          : offset==1 ? XLENPkg'('h0f00ffff) : XLENPkg'('h0f010000);
      check(!addr_mapped(addr) && !addr_cacheable(addr) && !addr_writable(addr),
            "unimplemented SRAM tail retained data PMA capabilities");
      check(!addr_zero_capable(addr), "unimplemented SRAM tail permits block zero");
    end
    check(addr_ptw_readable(XLENPkg'('h0f001ff8), 7), "last SRAM PTE span was rejected");
    check(!addr_ptw_readable(XLENPkg'('h0f002000), 3), "SRAM hole permits PTE reads");
    check(addr_atomic_capable(XLENPkg'('h0f001ffc), 3), "last SRAM AMO word rejected");
    check(!addr_atomic_capable(XLENPkg'('h0f002000), 3), "SRAM hole permits atomics");
    check(addr_zero_capable(XLENPkg'('h0f001fff)), "last SRAM zero block rejected");
    check(addr_executable(XLENPkg'('h0f001ffe), 1), "last SRAM compressed instruction rejected");
    check(!addr_executable(XLENPkg'('h0f001ffe), 3), "cross-boundary SRAM fetch was accepted");
    if (PmemBytes == 32'h40000000 || PmemBytes == 32'h80000000) begin
      for (int region = 0; region < (PmemBytes == 32'h80000000 ? 8 : 4); region++) begin
        automatic logic [XLENPkg-1:0] addr = XLENPkg'(32'h80000000 + 32'(region) * 32'h10000000);
        check(addr_mapped(addr) && addr_cacheable(addr) && addr_writable(addr),
              "DDR quadrant lacks RAM PMA");
        check(!addr_device(addr) && !addr_mmio(addr), "DDR classified as device");
        check(addr_ptw_readable(addr, 3) && addr_executable(addr, 3) && addr_atomic_capable(addr, 3
              ) && addr_zero_capable(addr), "DDR quadrant lacks PTW/fetch/atomic/zero capability");
      end
      if (PmemBytes == 32'h80000000) begin
        check(addr_cacheable(XLENPkg'('hffffffff)), "last 2 GiB DDR byte rejected");
        check(addr_ptw_readable(XLENPkg'('hfffffff8), 7), "last 2 GiB DDR PTE rejected");
        check(addr_executable(XLENPkg'('hfffffffe), 1), "last 2 GiB instruction rejected");
        check(!addr_executable(XLENPkg'('hfffffffe), 3), "fetch crossed 4 GiB boundary");
        check(!addr_mmio(XLENPkg'('hc0000000)) && !addr_mmio(XLENPkg'('hf0001800)),
              "upper DDR or old UART alias classified as MMIO");
      end else begin
        check(addr_cacheable(XLENPkg'('hbfffffff)), "last DDR byte rejected");
        check(addr_ptw_readable(XLENPkg'('hbffffff8), 7), "last DDR PTE rejected");
        check(addr_executable(XLENPkg'('hbffffffe), 1), "last DDR instruction rejected");
        check(!addr_executable(XLENPkg'('hbffffffe), 3), "fetch crossed DDR boundary");
      end
`ifdef RAPT_RV64
      check(addr_cacheable(64'hffff_ffff_bfff_ffff), "sign-extended upper DDR rejected");
      check(!addr_mapped(64'h0000_0001_bfff_ffff), "malformed upper DDR alias accepted");
      if (PmemBytes == 32'h80000000) begin
        check(addr_cacheable(64'hffff_ffff_ffff_ffff), "sign-extended last DDR byte rejected");
        check(!addr_mapped(64'h0000_0001_ffff_ffff), "malformed 4 GiB alias accepted");
      end
`endif
    end else if (PmemBytes == 32'h10000000) begin
      check(!addr_mapped(XLENPkg'('h90000000)) && !addr_cacheable(XLENPkg'('hbfffffff)),
            "default platform unexpectedly gained the KU15P DDR window");
    end
    check(addr_device(XLENPkg'('h11001800)) && !addr_cacheable(XLENPkg'('h11001800)),
          "LiteX UART must remain device memory");
    check(!addr_ptw_readable(XLENPkg'('h11001800), 3) && !addr_atomic_capable(
          XLENPkg'('h11001800), 3) && !addr_zero_capable(XLENPkg'('h11001800)),
          "MMIO gained RAM capabilities");
    $display("PASS: physical-address classification passed");
    $finish;
  end
endmodule
