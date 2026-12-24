`include "rapt.svh"
`include "rapt_soc_if.svh"

// Exercise independent scalar AW, W and B handshakes at the L2 boundary.
// Only supply memory data for expected read-for-ownership requests.
module tb_l2_write_coalesce #(
    parameter bit Inclusive = 1'b0
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int Bytes = DataW / 8;
  localparam logic [2:0] Size = 3'($clog2(Bytes));
  localparam int Words = 64 / Bytes;
  typedef logic [XLEN-1:0] addr_t;
  typedef logic [DataW-1:0] word_t;
  localparam addr_t Base   = XLEN'('h8004_0000);
  localparam addr_t Stride = XLEN'(64) << `RAPT_L2_LEN;
  logic clock = 0, reset = 1;
  logic probe, probe_ack, release_data_valid, release_data_ready;
  logic invalidate;
  addr_t probe_addr, release_addr, release_data, block_addr;
  axi4_if #(.XLEN(XLEN)) axi_s ();
  axi4_if #(.XLEN(XLEN)) axi_m ();

  rapt_l2 #(
      .XLEN(XLEN),
      .Inclusive(Inclusive)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cbo_inval_i(invalidate),
      .cbo_block_i(block_addr[XLEN-1:6]),
      .probe_valid_o(probe),
      .probe_addr_o(probe_addr),
      .probe_ready_i(probe_ack),
      .probe_release_valid_i(release_data_valid),
      .probe_release_addr_i(release_addr),
      .probe_release_data_i(release_data),
      .probe_release_ready_o(release_data_ready),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i('0),
      .release_last_i(1'b0),
      .release_ready_o(),
      .release_ack_o(),
      .l1d_writeback_pending_i(1'b0),
      .probe_window_o(),
      .axi_s,
      .axi_m
  );

  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  function automatic word_t pattern(input addr_t line, input int index);
    return DataW'(128'hfedc_ba98_0123_4567_7654_3210_a5a5_5a5a) ^ DataW'(line + XLEN'(index));
  endfunction

  function automatic logic [IdW-1:0] write_id(input int n);
    return 4'(3 + n % 4);
  endfunction

  task automatic put(input addr_t addr, input word_t data, input int n,
                     input logic [Bytes-1:0] mask = '1);
    send_l2_aw(addr, write_id(n), 4'hf, Size);
    send_l2_w(data, mask);
    check(!axi_s.bvalid, "premature B during scalar gather");
  endtask

  task automatic full_line(input addr_t line);
    for (int w = 0; w < Words; w++) begin
      put(line + XLEN'(w * Bytes), pattern(line, w), w);
      check(!axi_m.arvalid, "full line issued RFO during gather");
    end
  endtask

  task automatic responses(input int count, input logic [1:0] resp = 0, input int start = 0);
    for (int b = 0; b < count; b++) begin
      for (int t = 0; t < 128 && !axi_s.bvalid; t++) tick(1);
      repeat (2) begin
        check(axi_s.bvalid && axi_s.bid == write_id(start + b) && axi_s.bresp == resp,
              "missing, reordered or unstable B");
        check(!axi_m.arvalid && !axi_m.awvalid, "unexpected outer transaction before B");
        tick(1);
      end
      axi_s.bready = 1;
      tick(1);
      axi_s.bready = 0;
    end
    check(!axi_s.bvalid, "extra B");
  endtask

  task automatic expect_read(input word_t data);
    for (int t = 0; t < 128 && !axi_s.rvalid; t++) tick(1);
    check(
        axi_s.rvalid && axi_s.rid == 1 && axi_s.rlast && axi_s.rresp == 0
          && axi_s.rdata == data && !axi_m.arvalid,
        $sformatf("RAW read %h returned %h, expected %h", axi_s.araddr, axi_s.rdata, data));
    axi_s.rready = 1;
    tick(1);
    axi_s.rready = 0;
  endtask

  task automatic read_word(input addr_t addr, input word_t data);
    send_l2_ar_len(addr, 1, 0, 2'b01, 4'hf, Size);
    expect_read(data);
  endtask

  task automatic refill(input addr_t line, input bit error = 0);
    logic [IdW-1:0] id;
    logic [7:0] len;
    addr_t addr;
    accept_l2_downstream_ar(id, addr, len);
    check(addr == line && len == 8'(Words - 1) && axi_m.arsize == Size,
          "missing or misdirected RFO");
    tick(4);
    for (int w = 0; w < Words; w++) begin
      check(!axi_s.bvalid, "B escaped before refill completion");
      return_l2_downstream_r(id, pattern(line, w), w == Words - 1, error && w == 2 ? 2'b10 : 0);
    end
  endtask

  // Hold both AW and B off to exercise the victim reservation until B.
  task automatic writeback(input addr_t line, input bit error = 0, input bit owner = 0);
    logic [IdW-1:0] id;
    for (int t = 0; t < 128 && !axi_m.awvalid; t++) tick(1);
    tick(3);
    check(
        axi_m.awvalid && axi_m.awaddr == line && axi_m.awlen == 8'(Words - 1)
          && axi_m.awsize == Size,
        "wrong dirty victim address or length");
    id = axi_m.awid;
    axi_m.awready = 1;
    tick(1);
    axi_m.awready = 0;
    for (int w = 0; w < Words; w++) begin
      for (int t = 0; t < 64 && !axi_m.wvalid; t++) tick(1);
      tick(w % 3 + 1);
      check(axi_m.wvalid && &axi_m.wstrb && axi_m.wlast == (w == Words - 1),
            "invalid writeback beat");
      check(axi_m.wdata == ((owner && w == 0) ? '1 : pattern(line, w)), "dirty victim corrupted");
      axi_m.wready = 1;
      tick(1);
      axi_m.wready = 0;
    end
    tick(5);
    check(!axi_s.bvalid && !axi_m.arvalid, "write retired or read memory before victim B");
    return_l2_downstream_b(id, error ? 2'b10 : 2'b00);
  endtask

  task automatic check_scalar(input addr_t line);
    // Visit words out of order. The last byte completes coverage, with a
    // younger value replacing the older byte in the same WSTRB lane.
    put(line, '0, 0, Bytes'(1));
    for (int w = Words - 1; w > 0; w--) put(line + XLEN'(w * Bytes), pattern(line, w), Words - w);
    put(line, pattern(line, 0), Words, Bytes'(1));
    put(line, pattern(line, 0), Words + 1, ~Bytes'(1));
    // A following reader must see the install even with B backpressured.
    send_l2_ar_len(line, 1, 0, 2'b01, 4'hf, Size);
    expect_read(pattern(line, 0));
    responses(Words + 2);
    for (int w = 1; w < Words; w++) read_word(line + XLEN'(w * Bytes), pattern(line, w));
  endtask

  task automatic check_partial(input addr_t line);
    word_t data;
    put(line, '1, 0, Bytes'(3));
    put(line, '0, 1, Bytes'(2));
    put(line + XLEN'(Bytes), '0, 2, '0);
    // AR ends gathering. It may not bypass the earlier partial W beats.
    axi_s.araddr = line;
    axi_s.arid = 1;
    axi_s.arvalid = 1;
    tick(2);
    check(!axi_s.arready && !axi_s.rvalid, "AR bypassed pending stores");
    refill(line);
    send_l2_ar_len(line, 1, 0, 2'b01, 4'hf, Size);
    data = pattern(line, 0);
    data[15:0] = 16'h00ff;
    expect_read(data);
    responses(3);
    read_word(line + XLEN'(Bytes), pattern(line, 1));
  endtask

  task automatic check_late_data(input addr_t line, input bit error);
    put(line, '1, 0);
    put(line + XLEN'(Bytes), '1, 1);
    send_l2_aw(line + XLEN'(Bytes * 2), write_id(2), 4'hf, Size);
    // Do not send W until the preceding B responses have both retired.
    // Change the idle bus address so replay must use the saved AW.
    axi_s.awaddr = line + 64;
    refill(line, error);
    responses(2, error ? 2'b10 : 2'b00);
    send_l2_w_full('0);
    if (error) refill(line);
    responses(1, 0, 2);
    read_word(line, error ? pattern(line, 0) : '1);
    read_word(line + XLEN'(Bytes * 2), '0);
  endtask

  task automatic check_response_capacity(input addr_t line);
    // Keep overwriting one word until the ordered B queue fills. The group
    // must make progress even if the master withholds BREADY indefinitely.
    for (int i = 0; i < `RAPT_L2_WBUF_DEPTH; i++) put(line, DataW'(i), i);
    refill(line);
    for (int t = 0; t < 128 && !axi_s.bvalid; t++) tick(1);
    repeat (5) begin
      check(!axi_s.awready && !axi_s.wready && axi_s.bvalid && axi_s.bid == write_id(0),
            "response queue overflow or stalled head");
      tick(1);
    end
    responses(`RAPT_L2_WBUF_DEPTH);
    read_word(line, DataW'(`RAPT_L2_WBUF_DEPTH - 1));
    read_word(line + XLEN'(Bytes), pattern(line, 1));
  endtask

  task automatic check_burst(input addr_t line, input bit wrap, input bit gap = 0);
    int beats, w;
    word_t expected;
    beats = wrap ? Words : 2 * Words;
    axi_s.awaddr = line + (wrap ? XLEN'(Bytes) : '0);
    axi_s.awlen = 8'(beats - 1);
    axi_s.awsize = 3'(wrap ? $clog2(Bytes) : $clog2(Bytes) - 1);
    axi_s.awburst = wrap ? 2'b10 : 2'b01;
    axi_s.awid = write_id(0);
    axi_s.awvalid = 1;
    do @(posedge clock); while (!axi_s.awready);
    #1;
    axi_s.awvalid = 0;
    for (int b = 0; b < beats; b++) begin
      w = wrap ? (b + 1) % Words : b / 2;
      axi_s.wdata = ~pattern(line, w);
      axi_s.wstrb = wrap ? '1 : Bytes'((1 << (Bytes / 2)) - 1) << ((b % 2) * (Bytes / 2));
      if (gap && b == 0) axi_s.wstrb[0] = 0;
      axi_s.wlast = b == beats - 1;
      axi_s.wvalid = 1;
      do @(posedge clock); while (!axi_s.wready);
      #1;
      axi_s.wvalid = 0;
    end
    if (gap) refill(line);
    responses(1);
    for (int i = 0; i < Words; i++) begin
      expected = ~pattern(line, i);
      if (gap && i == 0) expected[7:0] = ~expected[7:0];
      read_word(line + XLEN'(i * Bytes), expected);
    end
  endtask

  // Keep WVALID high across many cache lines. This wraps the Put FIFO,
  // exercises simultaneous enqueue/dequeue and stalls W while lines install.
  task automatic check_long_burst(input addr_t line);
    localparam int Beats = 128;
    int stalls;
    stalls = 0;
    axi_s.awaddr = line;
    axi_s.awlen = 8'(Beats - 1);
    axi_s.awsize = Size;
    axi_s.awburst = 2'b01;
    axi_s.awid = write_id(0);
    axi_s.awvalid = 1;
    do @(posedge clock); while (!axi_s.awready);
    #1;
    axi_s.awvalid = 0;
    axi_s.wvalid = 1;
    axi_s.wstrb = '1;
    for (int b = 0; b < Beats; b++) begin
      axi_s.wdata = pattern(line, b) ^ {Bytes{8'(b)}};
      axi_s.wlast = b == Beats - 1;
      do begin
        @(posedge clock);
        if (!axi_s.wready) stalls++;
        check(!axi_m.arvalid && !axi_s.bvalid, "long burst RFO or premature B");
      end while (!axi_s.wready);
      #1;
    end
    axi_s.wvalid = 0;
    check(stalls > 0, "Put queue backpressure was not exercised");
    responses(1);
    for (int b = 0; b < Beats; b++) begin
      read_word(line + XLEN'(b * Bytes), pattern(line, b) ^ {Bytes{8'(b)}});
    end
  endtask

  task automatic acquire(input addr_t line);
    axi_s.rready = 1;
    send_l2_ar(line, 2);
    refill(line);
    tick(12);
    axi_s.rready = 0;
  endtask

  task automatic probe_dirty(input addr_t line);
    for (int t = 0; t < 64 && !probe; t++) tick(1);
    check(probe && probe_addr == line && !axi_m.arvalid && !axi_s.bvalid,
          "resident D owner was not probed");
    // Probe returns one architectural word per transfer, even on a wide bus.
    for (int lane = 0; lane < DataW / XLEN; lane++) begin
      release_addr = line + XLEN'(lane * (XLEN / 8));
      release_data = '1;
      release_data_valid = 1;
      probe_ack = lane == DataW / XLEN - 1;
      @(posedge clock);
      check(release_data_ready, "owner data rejected");
      #1;
    end
    release_data_valid = 0;
    probe_ack = 0;
  endtask

  task automatic check_owner(input addr_t line, input bit full);
    acquire(line);
    if (full) full_line(line);
    else put(line, DataW'('he7), 0, Bytes'(1));
    probe_dirty(line);
    responses(full ? Words : 1);
    read_word(line, full ? pattern(line, 0) : ~DataW'('h18));
    read_word(line + XLEN'(Bytes), pattern(line, 1));
  endtask

  task automatic check_victim(input addr_t line);
    addr_t victim, target;
    // Every way is dirty. Response slots wrap several times.
    for (int way = 0; way < 8; way++) begin
      full_line(line + Stride * XLEN'(way));
      responses(Words);
    end
    target = line + 8 * Stride;
    for (int attempt = 0; attempt < 2; attempt++) begin
      full_line(target);
      for (int t = 0; t < 64 && !axi_m.awvalid; t++) tick(1);
      victim = axi_m.awaddr;
      check(victim >= line && victim < target && (victim - line) % Stride == 0,
            "dirty writeback did not select a resident way");
      writeback(victim, attempt == 0);
      responses(Words, attempt == 0 ? 2'b10 : 0);
      if (attempt == 0) read_word(victim, pattern(victim, 0));
    end
    read_word(target, pattern(target, 0));
  endtask

  task automatic invalidate_line(input addr_t line);
    block_addr = line;
    invalidate = 1;
    tick(1);
    invalidate = 0;
  endtask

  task automatic check_probed_victim(input addr_t line);
    addr_t victim;
    for (int way = 0; way < 8; way++) acquire(line + Stride * XLEN'(way));
    full_line(line + 8 * Stride);
    for (int t = 0; t < 64 && !probe; t++) tick(1);
    victim = probe_addr;
    check(victim >= line && victim < line + 8 * Stride && (victim - line) % Stride == 0,
          "replacement probed the wrong line");
    probe_dirty(victim);
    writeback(victim, 1, 1);
    responses(Words, 2'b10);
    // The owner has relinquished its copy. Its last dirty data must still
    // be present and retryable after an eviction error.
    read_word(victim, '1);
    invalidate_line(victim);
    writeback(victim, 0, 1);
  endtask

  task automatic check_maintenance(input addr_t line);
    full_line(line);
    invalidate_line(line);
    responses(Words);
    writeback(line);
    axi_s.rready = 1;
    send_l2_ar_len(line, 1, 0, 2'b01, 4'hf, Size);
    refill(line);
    tick(12);
    axi_s.rready = 0;
  endtask

  initial begin
    #500000;
    $fatal(1, "L2 write coalescing timeout");
  end

  initial begin
    init_l2_axi(0);
    axi_s.rready = 0;
    invalidate = 0;
    probe_ack = 0;
    release_data_valid = 0;
    tick(5);
    reset = 0;
    for (int t = 0; t < 1200 && !axi_s.awready; t++) tick(1);
    check(axi_s.awready, "directory wipe timed out");
    check_scalar(Base);
    check_partial(Base + 64);
    check_late_data(Base + 128, 0);
    check_late_data(Base + 192, 1);
    check_burst(Base + 256, 0);
    check_burst(Base + 320, 1);
    check_victim(Base + 384);
    check_maintenance(Base + 448);
    check_burst(Base + 768, 0, 1);
    check_response_capacity(Base + 832);
    check_long_burst(Base + 4096);
    if (Inclusive) begin
      check_owner(Base + 512, 0);
      check_owner(Base + 576, 1);
      acquire(Base + 640);
      invalidate_line(Base + 640);
      probe_dirty(Base + 640);
      writeback(Base + 640, 0, 1);
      check_probed_victim(Base + 704);
    end
    $display("PASS: RV%0d L2 write coalescing, bus=%0d Inclusive=%0d", XLEN, DataW, Inclusive);
    $finish;
  end
endmodule
