`include "rapt.svh"
`include "rapt_if.svh"

// A ready cache must not acknowledge an incoming DM descriptor before capture.
module tb_debug_l1d;
  localparam int Xlen = `RAPT_XLEN;
  localparam int WordSize = $clog2(Xlen / 8);
  localparam logic [Xlen-1:0] Ram = Xlen'(32'h8000_0100);
  localparam logic [Xlen-1:0] Rom = Xlen'(32'h2000_0000);
  localparam logic [Xlen-1:0] Data = Xlen'(64'hfe12_3456_789a_bcde);
  logic clock = 0, reset = 1;
  always #5 clock = !clock;

  rapt_debug_if debug ();
  lsu_l1d_if core ();
  lsu_l1d_if cache ();
  rapt_debug_l1d dut (.*);

  task automatic check_idle;
    if (cache.rvalid || cache.wvalid || cache.wdebug || debug.mem_ready)
      $fatal(1, "early or repeated cache request");
  endtask

  task automatic access (input logic wr, input logic [1:0] size, input logic fail);
    logic [4:0] expected_alu;
    expected_alu = {2'b0, size < 2'(WordSize), size};
    debug.mem_valid = 1;
    debug.mem_write = wr;
    debug.mem_size = size;
    debug.mem_addr = Ram;
    debug.mem_wdata = Data;
    cache.wready = 1;
    cache.rready = 1;
    #1;
    check_idle();
    @(negedge clock);
    cache.wready = !wr;
    cache.rready = wr;
    repeat (3) begin
      #1;
      if (!cache.wdebug || !cache.ordered || !cache.wprecise || debug.mem_ready
          || core.rready || core.wready || core.idle)
        $fatal(1, "lost exclusive ownership during stall");
      if (cache.wvalid != wr || cache.rvalid == wr) $fatal(1, "wrong request");
      if (wr) begin
        if (cache.waddr != Ram || cache.wdata != Data || cache.walu != 8'((1 << (1 << size)) - 1))
          $fatal(1, "wrong store descriptor");
      end else if (cache.raddr != Ram || cache.ralu != expected_alu
                   || cache.rorig_size_m1 != 4'((1 << size) - 1))
        $fatal(1, "wrong load descriptor");
      @(negedge clock);
    end
    cache.wready = wr;
    cache.rready = !wr;
    cache.werr = wr && fail;
    cache.trap = !wr && fail;
    #1;
    if (!debug.mem_ready || debug.mem_error != fail || (!wr && debug.mem_rdata != Data)
        || core.werr || core.trap || core.rready || core.wready)
      $fatal(1, "wrong response");
    @(negedge clock);
    debug.mem_valid = 0;
    cache.werr = 0;
    cache.trap = 0;
    #1;
    check_idle();
  endtask

  initial begin
    core.rvalid = 0;
    core.rvalid_b = 0;
    core.wvalid = 0;
    core.wprecise = 0;
    core.raddr = Ram;
    core.waddr = Ram;
    debug.mem_valid = 0;
    cache.idle = 1;
    cache.rready = 0;
    cache.wready = 0;
    cache.trap = 0;
    cache.werr = 0;
    cache.rdata = Data;
    repeat (2) @(negedge clock);
    reset = 0;
    for (int size = 0; size <= WordSize; size++) begin
      access (0, 2'(size), 0);
      access (1, 2'(size), 0);
    end
    access (0, 2, 1);
    access (1, 2, 1);

    // Reset can discard the local request. An ordinary ndmreset reaches
    // this port only after the outstanding request has drained.
    debug.mem_valid = 1;
    cache.wready = 0;
    @(negedge clock);
    if (!cache.wvalid) $fatal(1, "missing store before reset");
    reset = 1;
    debug.mem_valid = 0;
    @(negedge clock);
    reset = 0;
    check_idle();

    // A denied write returns a local fault without offering a cache beat.
    debug.mem_addr = Rom;
    debug.mem_valid = 1;
    cache.wready = 0;
    #1;
    check_idle();
    @(negedge clock);
    if (!debug.mem_ready || !debug.mem_error || cache.wvalid || cache.rvalid)
      $fatal(1, "ROM write not rejected locally");
    @(negedge clock);
    debug.mem_valid = 0;
    #1;
    check_idle();

    // The normal path still passes a live request and response in one cycle.
    core.rvalid = 1;
    cache.rready = 1;
    #1;
    if (!cache.rvalid || cache.raddr != Ram || !core.rready || core.rdata != Data)
      $fatal(1, "normal read delayed");
    core.rvalid = 0;
    core.wvalid = 1;
    cache.wready = 1;
    #1;
    if (!cache.wvalid || cache.waddr != Ram || !core.wready || cache.wdebug)
      $fatal(1, "normal write delayed");
    $display("PASS: Debug L1D handoff RV%0d PA%0d", Xlen, `RAPT_PADDR_BITS);
    $finish;
  end
endmodule
