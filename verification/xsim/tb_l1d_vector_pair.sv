`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// One-word refills let the test control sector validity independently.
module tb_l1d_vector_pair;
  localparam int XLEN = `RAPT_XLEN;
  localparam int BeatWords = `RAPT_MEM_DATA_W / XLEN;
  localparam logic [63:0] Base = 64'h8000_0000;
  localparam logic [63:0] Low = 64'h1122_3344_5566_7788;
  localparam logic [63:0] High = 64'h89ab_cdef_0123_4567;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic fill(input logic [63:0] addr, value);
    lsu_l1d.raddr = XLEN'(addr);
    lsu_l1d.rvalid = 1;
    for (int cycle = 0; cycle < 40; cycle++) begin
      #1;
      check(!lsu_l1d.trap && !lsu_l1d.rready, "unexpected resident sector");
      if (l1d_bus.arvalid) begin
        check(l1d_bus.araddr == XLEN'(addr), "wrong fill address");
        l1d_bus.rready = 1;
        tick(1);
        l1d_bus.rready = 0;
        l1d_bus.rdata = '0;
        l1d_bus.rdata[(int'(addr >> $clog2(XLEN / 8)) % BeatWords)*XLEN+:XLEN] = XLEN'(value);
        l1d_bus.rvalid = 1;
        #1;
        check(lsu_l1d.rready && lsu_l1d.rdata == XLEN'(value), "bad fill response");
        tick(1);
        l1d_bus.rvalid = 0;
        lsu_l1d.rvalid = 0;
        tick(3);
        return;
      end
      tick(1);
    end
    fail("fill timeout");
  endtask

  task automatic read_hit(input logic [63:0] addr, lo, hi, input bit pair, both);
    lsu_l1d.raddr = XLEN'(addr);
    lsu_l1d.rvalid = 1;
    lsu_l1d.rpair = pair;
    lsu_l1d.rcheck_valid = pair;
    lsu_l1d.rcheck_size_m1 = 15;
    lsu_l1d.rorig_size_m1 = 15;
    tick(1);
    check(lsu_l1d.rready && !lsu_l1d.trap && !l1d_bus.arvalid, "expected single-cycle hit");
    check(lsu_l1d.rdata == XLEN'(lo), "wrong low data");
    check(lsu_l1d.rpair_hit == both, "wrong adjacent sector qualification");
    if (both) check(lsu_l1d.rdata_hi == hi, "wrong high data");
    tick(1);
    lsu_l1d.rvalid = 0;
    lsu_l1d.rpair = 0;
    lsu_l1d.rcheck_valid = 0;
    tick(1);
  endtask

  task automatic write_pair(input logic [63:0] addr, lo, hi, input bit retry);
    lsu_l1d.waddr = XLEN'(addr);
    lsu_l1d.walu = 8'hff;
    lsu_l1d.wprecise = 1;
    lsu_l1d.wdata = XLEN'(lo);
    lsu_l1d.wdata_hi = hi;
    lsu_l1d.wvalid = 1;
    lsu_l1d.wpair = 1;
    #1;
    check(lsu_l1d.wpair_retry == retry, "wrong pair retry");
    check(lsu_l1d.wready == !retry && !lsu_l1d.werr, "wrong store acknowledgement");
    check(!l1d_bus.awvalid, "pair leaked to the bus");
    tick(1);
    lsu_l1d.wvalid = 0;
    lsu_l1d.wpair = 0;
  endtask

  initial begin
    init_l1d_inputs();
    l1d_bus.rready = 0;
    tick(3);
    reset = 0;
    if (`RAPT_VLSU_MEM_BITS == 64) begin
      // RV32 uses scalar cache words. Fill both neighbors and make sure
      // neither word advertises an adjacent doubleword to the bridge.
      lsu_l1d.ralu = XLEN == 32 ? `RAPT_ALU_LW__ : `RAPT_ALU_LD__;
      tick(3);
      fill(Base, Low);
      fill(Base + 64'(XLEN / 8), High);
      read_hit(Base, Low, '0, 0, 0);
      read_hit(Base + 64'(XLEN / 8), High, '0, 0, 0);
      check(!lsu_l1d.wpair_retry && !dut.PairPort, "unexpected wide cache port");
      $display("PASS: L1D narrow vector fallback XLEN=%0d", XLEN);
    end else begin
      lsu_l1d.ralu = `RAPT_ALU_LD__;
      tick(3);
      write_pair(Base, ~Low, ~High, 1);
      fill(Base, Low);
      write_pair(Base, ~Low, ~High, 1);
      read_hit(Base, Low, '0, 1, 0);
      fill(Base + 8, High);
      read_hit(Base, Low, High, 1, 1);
      write_pair(Base + 8, ~Low, ~High, 1);
      read_hit(Base, Low, High, 1, 1);
      for (int i = 2; i < 8; i++) fill(Base + 64'(8 * i), Low + 64'(i));
      // A different pair every clock, with no gap for the registered write.
      for (int i = 0; i < 4; i++) write_pair(Base + 64'(16 * i), ~Low + 64'(i), ~High - 64'(i), 0);
      tick(3);
      check(&dut.u_tags.dirty_update[dut.store_hit_way], "missing dirty sector after paired write");

      // Four tags in one set. Each way rotates the low bank by two lanes.
      for (int way = 1; way < 4; way++) begin
        fill(Base + 64'(4096 * way), Low + 64'(way));
        fill(Base + 64'(4096 * way + 8), High + 64'(way));
      end
      for (int way = 1; way < 4; way++)
      read_hit(Base + 64'(4096 * way), Low + 64'(way), High + 64'(way), 1, 1);
      for (int i = 0; i < 4; i++) begin
        read_hit(Base + 64'(16 * i), ~Low + 64'(i), ~High - 64'(i), 1, 1);
        read_hit(Base + 64'(16 * i + 8), ~High - 64'(i), '0, 0, 0);
      end
      $display("PASS: L1D paired reads, partial misses and pipelined writes");
    end
    $finish;
  end
endmodule
