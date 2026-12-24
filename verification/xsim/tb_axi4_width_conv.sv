`include "rapt.svh"
`include "rapt_soc_if.svh"

// Native line traffic and upper-lane peripheral transactions share the
// board bridge. Stall each direction independently at a half-beat boundary.
module tb_axi4_width_conv;
  logic clock = 0, reset = 1;
  always #5 clock = !clock;
  axi4_if #(.DataW(128)) wide ();
  axi4_if #(.DataW(64)) narrow ();

  rapt_axi4_width_conv dut (
      .clock,
      .reset,
      .upstream(wide),
      .downstream(narrow)
  );
  `include "tb_common.svh"

  localparam logic [63:0] Base = 64'h80000400;
  localparam logic [63:0] Io = 64'h1000000c;
  localparam logic [63:0] Pattern = 64'hfedcba9800123456;

  task automatic line_read();
    wide.arvalid = 1;
    wide.arid = 9;
    wide.araddr = Base;
    wide.arsize = 4;
    wide.arlen = 3;
    wide.arburst = 1;
    wide.arcache = 15;
    tick(2);
    check(
        !wide.arready && narrow.arvalid && narrow.arlen == 7 && narrow.arsize == 3
          && narrow.araddr == Base && narrow.arid == 9,
        "AR conversion");
    narrow.arready = 1;
    tick(1);
    wide.arvalid = 0;
    narrow.rid = 9;
    for (int i = 0; i < 4; i++) begin
      wide.rready = 0;
      narrow.rvalid = 1;
      narrow.rdata = Pattern + 64'(2*i);
      narrow.rresp = i == 1 ? 2 : 0;
      narrow.rlast = 0;
      #1;
      check(narrow.rready && !wide.rvalid, "first half");
      tick(1);
      narrow.rdata = Pattern + 64'(2*i+1);
      narrow.rresp = i == 2 ? 3 : 0;
      narrow.rlast = i == 3;
      tick(2);
      check(
          wide.rvalid && !narrow.rready && wide.rid == 9 && wide.rlast == (i == 3)
            && wide.rdata == {narrow.rdata, Pattern + 64'(2*i)},
          "stalled read");
      check(wide.rresp == (i == 1 ? 2 : i == 2 ? 3 : 0), "half response");
      wide.rready = 1;
      tick(1);
    end
    narrow.rvalid = 0;
  endtask

  task automatic line_write();
    wide.awid = 5;
    wide.awaddr = Base + 64;
    wide.awvalid = 1;
    wide.awsize = 4;
    wide.awlen = 3;
    wide.awburst = 1;
    wide.awcache = 15;
    wide.wvalid = 1;
    wide.wlast = 0;
    wide.wdata = {Pattern+1'b1, Pattern};
    wide.wstrb = 16'hf33c;
    tick(1);
    check(
        !wide.wready && narrow.awvalid && narrow.awlen == 7 && narrow.awsize == 3
          && narrow.awaddr == Base + 64 && narrow.awid == 5,
        "AW conversion");
    narrow.awready = 1;
    tick(1);
    wide.awvalid = 0;
    for (int i = 0; i < 4; i++) begin
      wide.wdata = {Pattern + 64'(2*i+1), Pattern + 64'(2*i)};
      wide.wlast = i == 3;
      narrow.wready = 1;
      #1;
      check(
          narrow.wvalid && !wide.wready && narrow.wdata == wide.wdata[63:0]
            && narrow.wstrb == 8'h3c && !narrow.wlast,
          "low W");
      tick(1);
      narrow.wready = 0;
      tick(2);
      check(
          narrow.wvalid && !wide.wready && narrow.wdata == wide.wdata[127:64]
            && narrow.wstrb == 8'hf3 && narrow.wlast == (i == 3),
          "stalled high W");
      narrow.wready = 1;
      #1;
      check(wide.wready, "high W acceptance");
      tick(1);
    end
    wide.wvalid = 0;
    narrow.bvalid = 1;
    narrow.bid = 5;
    narrow.bresp = 2;
    tick(2);
    check(wide.bvalid && !narrow.bready && wide.bid == 5 && wide.bresp == 2, "single B");
    wide.bready = 1;
    tick(1);
    narrow.bvalid = 0;
  endtask

  initial begin
    wide.arvalid = 0;
    wide.rready = 0;
    wide.awvalid = 0;
    wide.wvalid = 0;
    wide.bready = 0;
    narrow.arready = 0;
    narrow.rvalid = 0;
    narrow.awready = 0;
    narrow.wready = 0;
    narrow.bvalid = 0;
    tick(3);
    reset = 0;
    fork
      line_write();
      line_read();
    join

    wide.araddr = Io;
    wide.arvalid = 1;
    wide.arsize = 2;
    wide.arlen = 0;
    wide.arburst = 0;
    wide.awaddr = Io;
    wide.awvalid = 1;
    wide.awsize = 2;
    wide.awlen = 0;
    wide.awburst = 0;
    #1;
    check(narrow.arvalid && narrow.araddr == Io && narrow.arsize == 2 && narrow.arlen == 0,
          "MMIO AR");
    check(narrow.awvalid && narrow.awaddr == Io && narrow.awsize == 2 && narrow.awlen == 0,
          "MMIO AW");
    tick(1);
    wide.arvalid = 0;
    wide.awvalid = 0;
    wide.wvalid = 1;
    wide.wdata = {Pattern, 64'd0};
    wide.wstrb = 16'hf000;
    wide.wlast = 1;
    narrow.rvalid = 1;
    narrow.rlast = 1;
    narrow.rdata = Pattern;
    narrow.rresp = 0;
    #1;
    check(wide.rvalid && wide.rlast && wide.rdata[127:64] == Pattern, "MMIO read lane");
    check(
        wide.wready && narrow.wvalid && narrow.wlast && narrow.wstrb == 8'hf0
          && narrow.wdata == Pattern,
        "MMIO write lane");
    tick(1);
    wide.wvalid = 0;
    narrow.rvalid = 0;
    narrow.bvalid = 1;
    tick(1);
    check(!narrow.wvalid && !wide.rvalid, "duplicate access");
    $display("PASS: AXI 128 to 64 lines, stalls, errors and upper MMIO lanes");
    $finish;
  end
endmodule
