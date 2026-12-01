`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// Exercise the L2-facing slice at the L1D MSHR and L1I ingress. Run with
// default-w4-l2 so all eight miss IDs are available.
module tb_l1d_l2_request_slice;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] Base = XLEN'(32'h80001000);
  logic clock = 1'b0, reset = 1'b1;
  always #5 clock = ~clock;
  mem_link_if mem ();
  l1i_bus_if l1i_bus ();
  l1d_bus_if l1d_bus ();
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  logic cacheable;
  rapt_bus #(
      .RegisterReads(1'b1)
  ) dut (
      .clock,
      .reset,
      .coherent_ready(1'b1),
      .coherent_request(),
      .coherent_write(),
      .coherent_addr(),
      .mem,
      .rd_req_cacheable(cacheable),
      .l1i_bus,
      .l1d_bus,
      .csr_bcast,
      .cmu_bcast
  );
  `include "tb_common.svh"

  task automatic check_read(input int id, input int offset, input int len, input logic [1:0] pbmt,
                            input bit noallocate);
    check(mem.rd_req_valid && mem.rd_req_id == 4'(id), "read owner or valid changed");
    check(mem.rd_req_addr == Base + XLEN'(offset), "read address changed");
    check(mem.rd_req_len == 8'(len) && mem.rd_req_burst == 2'b01, "burst changed");
    check(cacheable && mem.rd_req_pbmt == pbmt && mem.rd_req_noallocate == noallocate,
          "lost captured PMA, PBMT or allocation policy");
  endtask

  initial begin
    mem.rd_req_ready = 0;
    mem.rd_rsp_valid = 0;
    mem.wr_rsp_valid = 0;
    mem.wr_req_ready = 0;
    l1d_bus.awvalid = 0;
    l1d_bus.wvalid = 0;
    l1d_bus.arvalid = 0;
    l1d_bus.ar_mshr = 1;
    l1d_bus.ar_ptw = 0;
    l1d_bus.rstrb = XLEN == 64 ? 8'hff : 8'h0f;
    l1i_bus.arvalid = 0;
    l1i_bus.ar_ptw = 0;
    l1i_bus.arburst = 1;
    l1i_bus.arburst64 = 0;
    tick(2);
    reset = 0;
    l1d_bus.araddr = Base;
    l1d_bus.ar_mshr_id = 3'd3;
    l1d_bus.arlen = 7;
    l1d_bus.noallocate = 1;
    l1d_bus.arvalid = 1;
    #1;
    check(l1d_bus.rready && !mem.rd_req_valid, "request crossed an empty slice before the edge");
    tick(1);
    l1d_bus.arvalid = 0;
    check_read(11, 0, 7, 0, 1);

    l1i_bus.arvalid = 1;
    l1i_bus.araddr = Base + XLEN'(64);
    l1i_bus.rpbmt = 2'b01;
    l1i_bus.noallocate = 0;
    tick(1);
    l1i_bus.arvalid = 0;
    l1i_bus.rpbmt = 2'b10;
    l1d_bus.araddr = Base + XLEN'(128);
    l1d_bus.ar_mshr_id = 3'd1;
    l1d_bus.arlen = 3;
    l1d_bus.noallocate = 0;
    l1d_bus.arvalid = 1;
    tick(1);
    l1d_bus.arvalid = 0;
    repeat (3) begin
      check_read(11, 0, 7, 0, 1);
      tick(1);
    end
    mem.rd_req_ready = 1;
    tick(1);
    check_read(1, 64, 1, 1, 0);
    tick(1);
    check_read(9, 128, 3, 0, 0);
    tick(1);
    check(!mem.rd_req_valid, "accepted MSHR issued twice");
    for (int id = 1; id <= 3; id += 2) begin
      mem.rd_rsp_valid = 1;
      mem.rd_rsp_id = 4'(8 + id);
      mem.rd_rsp_last = 1;
      #1;
      check(l1d_bus.r_mshr && l1d_bus.r_mshr_id == 3'(id), "lost RLAST owner");
      tick(1);
    end
    mem.rd_rsp_valid = 0;
    check(l1d_bus.idle, "MSHR slots survived their final responses");
    $display("PASS: registered read admission, stalled AR ordering and MSHR ownership RV%0d", XLEN);
    $finish;
  end
endmodule
