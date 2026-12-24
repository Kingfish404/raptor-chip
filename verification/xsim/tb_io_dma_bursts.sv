`include "rapt.svh"
`include "rapt_soc_if.svh"

// AXI FIXED, unaligned INCR and WRAP under independent R/W/B backpressure.
// Use a sub-page RAM boundary to check rejection before the first side effect.
module tb_io_dma_bursts;
  localparam int X = `RAPT_XLEN;
  localparam int Bytes = X / 8;
  localparam int Size = $clog2(Bytes);
  localparam int Line = `RAPT_CACHE_LINE_BYTES;
  localparam logic [X-1:0] Base = X'('h80000000);
  logic clk = 0, reset = 1;
  always #5 clk = !clk;
  rapt_pkg::io_dma_req_t req;
  rapt_pkg::io_dma_rsp_t rsp;
  mem_link_if #(.XLEN(X)) mem ();
  logic hold, probe, release_ready, inject_error, released, wb_error;
  logic [X-1:0] probe_addr;
  logic read_live, write_live;
  bit line_stall, line_error;
  int line_beats;
  logic [7:0] read_left;
  logic read_error;
  logic [X-1:0] read_addr;
  // Only the addressed lane of the wide link carries valid data.
  always_comb begin
    mem.rd_rsp_data = '0;
    mem.rd_rsp_data[(int'(read_addr[$clog2(Bytes)]) % (`RAPT_MEM_DATA_W/X))*X+:X] = read_addr;
  end
  int reads, writes, probes;
  rapt_io_coherent_dma #(
      .XLEN(X),
      .NHARTS(1),
      .WriteBack(1),
      .RamBase(64'(Base)),
      .RamBytes(4112)
  ) dut (
      .clock(clk),
      .reset,
      .dma_i(req),
      .dma_o(rsp),
      .block_i(1'b0),
      .idle_o(),
      .waiting_o(),
      .start_allowed_i(1'b1),
      .hold_o(hold),
      .draining_o(),
      .drained_i(1'b1),
      .owns_link_o(),
      .probe_valid_o(probe),
      .probe_ready_i(!inject_error || released),
      .probe_addr_o(probe_addr),
      .release_valid_i(probe && inject_error && !released),
      .release_addr_i(probe_addr),
      .release_data_i('1),
      .release_ready_o(release_ready),
      .writeback_error_o(wb_error),
      .rd_cacheable_o(),
      .mem
  );
  assign mem.rd_req_ready = !read_live;
  assign mem.rd_rsp_valid = read_live;
  assign mem.rd_rsp_last = read_left == 0;
  assign mem.rd_rsp_id = 0;
  assign mem.rd_rsp_error = read_error && read_addr == Base + X'(Bytes);
  assign mem.wr_req_ready = !write_live && !line_stall;
  assign mem.wr_rsp_valid = write_live;
  assign mem.wr_rsp_error = inject_error || line_error;
  assign mem.wr_rsp_id = 0;
  always_ff @(posedge clk) begin
    if (reset) begin
      reads <= 0;
      writes <= 0;
      line_beats <= 0;
      probes <= 0;
      read_live <= 0;
      write_live <= 0;
      released <= 0;
    end else begin
      if (probe && (!inject_error || released)) probes <= probes + 1;
      if (probe && inject_error && release_ready) released <= 1;
      if (mem.rd_req_valid && mem.rd_req_ready) begin
        if (mem.rd_req_burst != 1 || mem.rd_req_size != 3'(Size)
            || int'(mem.rd_req_addr % X'(Line)) + int'(mem.rd_req_len) * Bytes >= Line)
          $fatal(1, "RAM read escaped the probed line");
        reads <= reads + 1;
        read_live <= 1;
        read_left <= mem.rd_req_len;
        read_addr <= mem.rd_req_addr;
      end else if (read_live && mem.rd_rsp_ready) begin
        read_live <= !mem.rd_rsp_last;
        read_left <= read_left - 1'b1;
        read_addr <= read_addr + X'(Bytes);
      end
      if (mem.wr_req_valid && mem.wr_req_line) begin
        int lo;
        logic [15:0] mask;
        lo = 2 * (line_beats % 4);
        mask = {~(8'd1 << (lo + 1)), ~(8'd1 << lo)};
        if (mem.wr_req_addr != Base + X'(64 + 8 * lo) || mem.wr_req_size != 4
            || 128'(mem.wr_req_data) != {64'(lo + 1), 64'(lo)}
            || 16'(mem.wr_req_strb) != mask || !hold)
          $fatal(1, "bad packed beat %0d", line_beats);
        if (mem.wr_req_ready) begin
          line_beats <= line_beats + 1;
          write_live <= lo == 6;
        end
      end else if (mem.wr_req_valid && mem.wr_req_ready) begin
        writes <= writes + 1;
        write_live <= 1;
        if (!inject_error && (mem.wr_req_addr != Base + X'(3*Bytes)
            || mem.wr_req_strb != (`RAPT_MEM_DATA_W/8)'({Bytes{1'b1}})
            || mem.wr_req_data != `RAPT_MEM_DATA_W'(writes)))
          $fatal(1, "unexpected FIXED write %h, data %h", mem.wr_req_addr, mem.wr_req_data);
      end else if (mem.wr_rsp_ready) write_live <= 0;
    end
  end
  function automatic rapt_pkg::axi_addr_t address(input int offset, input int beats,
                                                  input logic [1:0] burst);
    rapt_pkg::axi_addr_t a;
    a = '0;
    a.valid = 1;
    a.id = 4'd11;
    a.addr = Base + X'(offset);
    a.size = 3'(Size);
    a.len = 8'(beats - 1);
    a.burst = burst;
    return a;
  endfunction
  task automatic read_beat(input int offset, input bit last, input logic [1:0] resp);
    if (!rsp.rvalid) begin
      wait (rsp.rvalid);
      @(negedge clk);
    end
    if (rsp.rid != 11 || rsp.rresp != resp || rsp.rlast != last
        || (resp == 0 && rsp.rdata != Base + X'(offset)))
      $fatal(1, "unexpected R data %h resp %b last %b", rsp.rdata, rsp.rresp, rsp.rlast);
    req.rready = 1;
    @(negedge clk);
    req.rready = 0;
  endtask
  task automatic issue_read(input int offset, input int beats, input logic [1:0] burst);
    req.ar = address(offset, beats, burst);
    do @(posedge clk); while (!rsp.arready);
    @(negedge clk);
    req.ar.valid = 0;
  endtask
  task automatic write_beat(input int data, input bit last);
    req.wvalid = 1;
    req.wdata = X'(data);
    req.wstrb = '1;
    req.wlast = last;
    do @(posedge clk); while (!rsp.wready);
    @(negedge clk);
    req.wvalid = 0;
  endtask
  task automatic line_write(input bit malformed, error);
    int before_beats, before_probes;
    before_beats = line_beats;
    before_probes = probes;
    req.aw = address(64, 8, 1);
    do @(posedge clk); while (!rsp.awready);
    @(negedge clk);
    req.aw.valid = 0;
    req.bready = 0;
    line_error = error;
    line_stall = 1;
    for (int i = 0; i < 8; i++) begin
      repeat (2) @(negedge clk);
      if (hold || rsp.bvalid) $fatal(1, "stalled writer blocked CPU or completed early");
      req.wvalid = 1;
      req.wdata = X'(i);
      req.wstrb = ~(Bytes'(1) << i);
      req.wlast = i == 7 && !malformed;
      do @(posedge clk); while (!rsp.wready);
      @(negedge clk);
      req.wvalid = 0;
    end
    if (!malformed) begin
      wait (mem.wr_req_valid);
      repeat (3) @(negedge clk);
    end
    line_stall = 0;
    wait (rsp.bvalid);
    repeat (3) @(negedge clk);
    if (hold || !rsp.bvalid || rsp.bid != 11 || rsp.bresp != (error || malformed ? 2 : 0)
        || line_beats != before_beats + (malformed ? 0 : 4)
        || probes != before_probes + (malformed ? 0 : 1))
      $fatal(1, "bad DMA line completion");
    line_error = 0;
    req.bready = 1;
    @(negedge clk);
  endtask
  initial begin
    req = '0;
    read_error = 0;
    repeat (3) @(negedge clk);
    reset = 0;
    req.aw = address(3*Bytes, 2, 0);
    issue_read(2 * Bytes, 4, 2);
    req.aw.valid = 0;
    wait (rsp.rvalid);
    @(negedge clk);
    write_beat(0, 0);
    write_beat(1, 1);
    wait (rsp.bvalid);
    @(negedge clk);
    if (rsp.bresp != 0 || rsp.bid != 11) $fatal(1, "unexpected FIXED B");
    read_beat(2 * Bytes, 0, 0);
    read_beat(3 * Bytes, 0, 0);
    read_beat(0, 0, 0);
    read_beat(Bytes, 1, 0);
    // M1 same-cache-line fast path merges back-to-back beats in one line:
    // 1 probe for paused WRAP beat 0 + 1 for 2-beat FIXED write + 1 for WRAP beats 1..3 = 3.
    if (!rsp.bvalid || writes != 2 || reads != 4 || probes != 3 || hold)
      $fatal(
          1,
          "independent response backpressure (writes=%0d reads=%0d probes=%0d)",
          writes,
          reads,
          probes
      );
    req.bready = 1;

    issue_read(1, 2, 1);
    read_beat(0, 0, 0);
    read_beat(Bytes, 1, 0);
    issue_read(4112 - Bytes, 2, 1);
    read_beat(0, 0, 3);
    read_beat(0, 1, 3);
    issue_read(4096 - Bytes, 2, 1);
    read_beat(0, 0, 3);
    read_beat(0, 1, 3);
    if (probes != 4 || reads != 6)
      $fatal(1, "invalid burst reached RAM (probes=%0d reads=%0d)", probes, reads);

    // One probe and one RAM request. Keep the response register turning
    // over on consecutive clocks, including across a middle-beat error.
    req.rready = 1;
    read_error = 1;
    issue_read(0, 4, 1);
    for (int i = 0; i < 4; i++) begin
      if (i == 0) begin
        do @(posedge clk); while (!rsp.rvalid);
      end else @(posedge clk);
      if (!rsp.rvalid || rsp.rid != 11 || rsp.rdata != Base + X'(i*Bytes)
          || rsp.rlast != (i == 3) || rsp.rresp != (i == 1 ? 2 : 0))
        $fatal(1, "bad streaming beat %0d", i);
    end
    @(negedge clk);
    req.rready = 0;
    read_error = 0;
    if (probes != 5 || reads != 7) $fatal(1, "same-line read did not coalesce");

    issue_read(Line - 2 * Bytes, 4, 1);
    read_beat(Line - 2 * Bytes, 0, 0);
    read_beat(Line - Bytes, 0, 0);
    read_beat(Line, 0, 0);
    read_beat(Line + Bytes, 1, 0);
    if (probes != 7 || reads != 9) $fatal(1, "missing line split");

    // With R stalled, the link must become available independently of
    // RREADY. Only the suffix after the held word may be reissued.
    issue_read(0, 4, 1);
    wait (rsp.rvalid);
    repeat (8) begin
      @(posedge clk);
      if (!rsp.rvalid || rsp.rdata != Base || rsp.rlast) $fatal(1, "stalled R changed");
    end
    @(negedge clk);
    if (hold || read_live) $fatal(1, "stalled R retained link");
    read_beat(0, 0, 0);
    read_beat(Bytes, 0, 0);
    read_beat(2 * Bytes, 0, 0);
    read_beat(3 * Bytes, 1, 0);
    if (probes != 9 || reads != 11) $fatal(1, "bad retry after R stall");

    if (dut.PackLine) begin
      line_write(0, 0);
      line_write(0, 1);
      line_write(1, 0);
      $display("PASS: masked DMA lines, W and B stalls, write errors and invalid WLAST");
    end

    inject_error = 1;
    issue_read(0, 1, 1);
    read_beat(0, 1, 2);
    if (!wb_error || !released || !hold || writes != 3 || reads != 11)
      $fatal(1, "dirty writeback error lost");
    issue_read(Bytes, 1, 1);
    read_beat(0, 1, 2);
    if (writes != 3 || reads != 11) $fatal(1, "escaped failed writeback");
    $display("PASS: coherent DMA burst shapes, backpressure, aperture and WB errors RV%0d", X);
    $finish;
  end
  initial begin
    repeat (500) @(posedge clk);
    $fatal(1, "DMA burst watchdog");
  end
endmodule
