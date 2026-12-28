`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "rapt_soc.svh"

// ---- tb_router_clint_contract ----
// ---- tb_router_clint_subword ----
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_router_clint_subword;
  localparam int XLEN = `RAPT_XLEN;
  localparam int WB = XLEN / 8;
  localparam logic [XLEN-1:0] Cmp = XLEN'('h02004000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if core_axi (), offchip_axi ();
  clint_bus_if clint_bus ();
  plic_bus_if plic_bus ();
  wdt_bus_if wdt_bus ();
  rapt_router router (.*);
  rapt_clint #(
      .MTIME_DIV(1024)
  ) clint (
      .stop_time_i(1'b0),
      .clock,
      .reset,
      .clint_bus
  );
  `include "tb_common.svh"
  logic [63:0] expected;
  int commits = 0, cases = 0;
  always @(posedge clock) if (!reset && clint_bus.wvalid) commits++;
  task automatic read_cmp(input int off, input int size);
    logic [XLEN-1:0] want, held, mask;
    int lane;
    lane=off%WB;
    mask=size==WB ? '1 : (XLEN'(1)<<(8*size))-XLEN'(1);
    want=XLEN'(expected>>(off*8)) & mask;
    core_axi.araddr=Cmp+XLEN'(off);
    core_axi.arvalid=1;
    core_axi.arid=9;
    core_axi.arsize=3'($clog2(size));
    #1;
    check(core_axi.arready, "internal AR not ready");
    tick(1);
    core_axi.arvalid=0;
    core_axi.araddr=0;
    check(core_axi.rvalid && core_axi.rid == 9 && core_axi.rlast && core_axi.rresp == 0,
          "read ownership lost");
    check(((core_axi.rdata >> (8 * lane)) & mask) == want, "CLINT addressed subword mismatch");
    held = core_axi.rdata;
    tick(2);
    check(core_axi.rvalid && core_axi.rdata == held, "read changed under backpressure");
    core_axi.rready = 1;
    tick(1);
    core_axi.rready = 0;
  endtask
  task automatic write_cmp(input int off, input int size, input int mask, input bit early);
    logic [XLEN-1:0] data;
    int lane, before_count;
    lane=off%WB;
    data=XLEN'(64'h195b_6d7f_2345_6789)^XLEN'(mask+off);
    before_count=commits;
    core_axi.awaddr=Cmp+XLEN'(off);
    core_axi.awvalid=1;
    core_axi.awid=5;
    core_axi.awsize=3'($clog2(size));
    core_axi.wdata=data<<(lane*8);
    core_axi.wstrb=WB'(mask)<<lane;
    core_axi.wvalid=early;
    #1;
    check(core_axi.awready && !core_axi.wready, "internal AW/W phase mismatch");
    tick(1);
    core_axi.awvalid=0;
    core_axi.awaddr=XLEN'('h02000000);
    if (!early) tick(2);
    core_axi.wvalid = 1;
    #1;
    check(core_axi.wready, "internal W not accepted");
    tick(1);
    core_axi.wvalid = 0;
    for (int b = 0; b < size; b++)
      if ((mask & (1 << b)) != 0) expected[8*(off+b)+:8] = data[8*b+:8];
    check(commits == before_count + 1, "write duplicated or missing");
    check(clint.mtimecmp == expected, "CLINT subword changed unselected bytes");
    check(core_axi.bvalid && core_axi.bid == 5 && core_axi.bresp == 0,
          "write response ownership lost");
    tick(3);
    check(commits == before_count + 1 && core_axi.bvalid, "B backpressure repeated write");
    core_axi.bready = 1;
    tick(1);
    core_axi.bready = 0;
    read_cmp(off, size);
    read_cmp(0, 4);
    read_cmp(4, 4);
    cases++;
  endtask
  initial begin
    core_axi.arvalid=0;
    core_axi.araddr=0;
    core_axi.arid=0;
    core_axi.arlen=0;
    core_axi.arsize=0;
    core_axi.arburst=1;
    core_axi.arcache=0;
    core_axi.rready=0;
    core_axi.awvalid=0;
    core_axi.awaddr=0;
    core_axi.awid=0;
    core_axi.awlen=0;
    core_axi.awsize=0;
    core_axi.awburst=1;
    core_axi.awcache=0;
    core_axi.wvalid=0;
    core_axi.wdata=0;
    core_axi.wstrb=0;
    core_axi.wlast=1;
    core_axi.bready=0;
    offchip_axi.arready=0;
    offchip_axi.awready=0;
    offchip_axi.wready=0;
    offchip_axi.rvalid=0;
    offchip_axi.rdata=0;
    offchip_axi.rid=0;
    offchip_axi.rresp=0;
    offchip_axi.rlast=1;
    offchip_axi.bvalid=0;
    offchip_axi.bid=0;
    offchip_axi.bresp=0;
    plic_bus.rdata=0;
    tick(3);
    reset=0;
    expected='1;
    tick(1);
    for (int early = 0; early < 2; early++)
    for (int size = 1; size <= WB; size *= 2)
    for (int off = 0; off < 8; off += size)
    for (int mask = 0; mask < (1 << size); mask++) write_cmp(off, size, mask, early != 0);
    $display(
        "PASS: actual router/CLINT natural widths byte offsets masks ownership XLEN=%0d cases=%0d",
        XLEN, cases);
    $finish;
  end
endmodule


// ---- tb_router_clint_width ----
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_router_clint_width;
  localparam int XLEN = `RAPT_XLEN;
  localparam int WB = XLEN / 8;
  localparam logic [XLEN-1:0] Cmp = XLEN'('h02004000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if core_axi (), offchip_axi ();
  clint_bus_if clint_bus ();
  plic_bus_if plic_bus ();
  wdt_bus_if wdt_bus ();
  rapt_router router (.*);
  rapt_clint #(
      .MTIME_DIV(1024)
  ) clint (
      .stop_time_i(1'b0),
      .clock,
      .reset,
      .clint_bus
  );
  `include "tb_common.svh"
  logic [63:0] expected;
  int commits = 0, cases = 0;
  always @(posedge clock) if (!reset && clint_bus.wvalid) commits++;
  task automatic read_cmp(input int half);
    logic [XLEN-1:0] want, held;
    int lane;
    lane=(half*4)%WB;
    want=XLEN'(expected>>(half*32)) << (8*lane);
    core_axi.araddr=Cmp+XLEN'(half*4);
    core_axi.arvalid=1;
    core_axi.arid=9;
    core_axi.arsize=half==0 ? 3'($clog2(WB)) : 3'd2;
    #1;
    check(core_axi.arready, "internal AR not ready");
    tick(1);
    core_axi.arvalid=0;
    core_axi.araddr=0;
    check(core_axi.rvalid && core_axi.rid == 9 && core_axi.rlast && core_axi.rresp == 0,
          "read ownership lost");
    check(core_axi.rdata == want, "CLINT read lane/upper-half mismatch");
    held = core_axi.rdata;
    tick(2);
    check(core_axi.rvalid && core_axi.rdata == held, "read changed under backpressure");
    core_axi.rready = 1;
    tick(1);
    core_axi.rready = 0;
  endtask
  task automatic write_cmp(input int half, input int mask, input bit early, input bit native_word);
    logic [XLEN-1:0] data;
    int lane, nbytes, before_count;
    lane=(half*4)%WB;
    nbytes=native_word ? WB : 4;
    data=XLEN'(64'h195b_6d7f_2345_6789)^XLEN'(mask);
    before_count=commits;
    core_axi.awaddr=Cmp+XLEN'(half*4);
    core_axi.awvalid=1;
    core_axi.awid=5;
    core_axi.awsize=native_word ? 3'($clog2(WB)) : 3'd2;
    core_axi.wdata=data<<(lane*8);
    core_axi.wstrb=WB'(mask)<<lane;
    core_axi.wvalid=early;
    #1;
    check(core_axi.awready && !core_axi.wready, "internal AW/W phase mismatch");
    tick(1);
    core_axi.awvalid=0;
    core_axi.awaddr=XLEN'('h02000000);
    if (!early) tick(2);
    core_axi.wvalid = 1;
    #1;
    check(core_axi.wready, "internal W not accepted");
    tick(1);
    core_axi.wvalid = 0;
    for (int b = 0; b < nbytes; b++)
      if ((mask & (1 << b)) != 0) expected[8*(half*4+b)+:8] = data[8*b+:8];
    check(commits == before_count + 1, "write duplicated or missing");
    check(clint.mtimecmp == expected, "CLINT write changed unselected bytes");
    check(core_axi.bvalid && core_axi.bid == 5 && core_axi.bresp == 0,
          "write response ownership lost");
    tick(3);
    check(commits == before_count + 1 && core_axi.bvalid, "B backpressure repeated write");
    core_axi.bready = 1;
    tick(1);
    core_axi.bready = 0;
    read_cmp(0);
    read_cmp(1);
    cases++;
  endtask
  initial begin
    core_axi.arvalid=0;
    core_axi.araddr=0;
    core_axi.arid=0;
    core_axi.arlen=0;
    core_axi.arsize=0;
    core_axi.arburst=1;
    core_axi.arcache=0;
    core_axi.rready=0;
    core_axi.awvalid=0;
    core_axi.awaddr=0;
    core_axi.awid=0;
    core_axi.awlen=0;
    core_axi.awsize=0;
    core_axi.awburst=1;
    core_axi.awcache=0;
    core_axi.wvalid=0;
    core_axi.wdata=0;
    core_axi.wstrb=0;
    core_axi.wlast=1;
    core_axi.bready=0;
    offchip_axi.arready=0;
    offchip_axi.awready=0;
    offchip_axi.wready=0;
    offchip_axi.rvalid=0;
    offchip_axi.rdata=0;
    offchip_axi.rid=0;
    offchip_axi.rresp=0;
    offchip_axi.rlast=1;
    offchip_axi.bvalid=0;
    offchip_axi.bid=0;
    offchip_axi.bresp=0;
    plic_bus.rdata=0;
    tick(3);
    reset=0;
    expected='1;
    tick(1);
    for (int early = 0; early < 2; early++) begin
      for (int mask = 0; mask < (1 << WB); mask++) write_cmp(0, mask, early != 0, 1);
      for (int half = 0; half < 2; half++)
      for (int mask = 0; mask < 16; mask++) write_cmp(half, mask, early != 0, 0);
    end
    $display("PASS: actual router/CLINT lanes masks ownership XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule


// ---- tb_router_clint_strobe ----
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_router_clint_strobe;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if core_axi (), offchip_axi ();
  clint_bus_if clint_bus ();
  plic_bus_if plic_bus ();
  wdt_bus_if wdt_bus ();
  rapt_router dut (.*);
  rapt_clint clint (
      .stop_time_i(1'b0),
      .clock,
      .reset,
      .clint_bus
  );
  `include "tb_common.svh"
  int writes = 0;
  always @(posedge clock) if (!reset && clint_bus.wvalid) writes <= writes + 1;

  task automatic write_word(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                            input logic [Bytes-1:0] mask, input int delay_cycles);
    automatic int before_count=writes;
    automatic int offset=int'(addr & XLEN'(Bytes-1));
    core_axi.awaddr=addr;
    core_axi.awvalid=1;
    core_axi.wdata=data;
    core_axi.wstrb=mask;
    core_axi.wvalid=delay_cycles==0;
    #1;
    check(core_axi.awready, "AW not accepted from idle");
    tick(1);
    core_axi.awvalid=0;
    // Poison the live AW address: the W beat belongs to the captured AW.
    core_axi.awaddr=XLEN'('h80000000);
    if (delay_cycles != 0) tick(delay_cycles);
    core_axi.wvalid = 1;
    #1;
    check(core_axi.wready && clint_bus.wvalid, "CLINT W handshake missing");
    check(
        clint_bus.awaddr==addr && clint_bus.wstrb==(mask>>offset)
          && clint_bus.wdata==(data>>(offset*8)),
        "captured AW lane steering mismatch");
    check(!offchip_axi.wvalid && !plic_bus.wvalid, "internal write escaped target");
    tick(1);
    core_axi.wvalid = 0;
    for (int hold = 0; hold < 3; hold++) begin
      #1;
      check(core_axi.bvalid && core_axi.bid == 4'd9 && core_axi.bresp == 0,
            "B response not retained under backpressure");
      check(!clint_bus.wvalid && writes == before_count + 1, "CLINT write repeated");
      tick(1);
    end
    core_axi.bready = 1;
    tick(1);
    core_axi.bready = 0;
  endtask

  initial begin
    logic [63:0] expected;
    logic [XLEN-1:0] payload;
    core_axi.arvalid=0;
    core_axi.araddr=0;
    core_axi.arid=0;
    core_axi.arcache=0;
    core_axi.arburst=1;
    core_axi.arsize=2;
    core_axi.arlen=0;
    core_axi.rready=0;
    core_axi.awvalid=0;
    core_axi.awaddr=0;
    core_axi.awid=9;
    core_axi.awcache=0;
    core_axi.awburst=1;
    core_axi.awsize=2;
    core_axi.awlen=0;
    core_axi.wvalid=0;
    core_axi.wdata=0;
    core_axi.wstrb=0;
    core_axi.wlast=1;
    core_axi.bready=0;
    offchip_axi.arready=0;
    offchip_axi.rvalid=0;
    offchip_axi.rdata=0;
    offchip_axi.rid=0;
    offchip_axi.rresp=0;
    offchip_axi.rlast=0;
    offchip_axi.awready=0;
    offchip_axi.wready=0;
    offchip_axi.bvalid=0;
    offchip_axi.bid=0;
    offchip_axi.bresp=0;
    plic_bus.rdata=0;
    plic_bus.meip=0;
    plic_bus.seip=0;
    plic_bus.ext_irq=0;
    tick(2);
    reset = 0;
    tick(1);
    expected = '1;
    for (int half = 0; half < 2; half++)
    for (int mask = 0; mask < (1 << Bytes); mask++) begin
      automatic int offset = (half * 4) % Bytes;
      payload = XLEN'(64'h0123456789abcdef) ^ XLEN'(mask);
      write_word(XLEN'('h02004000) + XLEN'(half) * XLEN'(4), payload, Bytes'(mask), mask % 3);
      for (int b = offset; b < Bytes; b++)
      if ((mask & (1 << b)) != 0) expected[half*32+(b-offset)*8+:8] = payload[b*8+:8];
      check(clint.mtimecmp == expected, "router/CLINT end-to-end byte update mismatch");
    end
    $display("PASS: router CLINT WSTRB ownership and B backpressure XLEN=%0d writes=%0d", XLEN,
             writes);
    $finish;
  end
endmodule


// ---- tb_router_plic_contract ----
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_router_plic_contract;
  localparam int XLEN = `RAPT_XLEN, WB = XLEN / 8;
  localparam logic [XLEN-1:0] Base = XLEN'('h0c000000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if core_axi (), offchip_axi ();
  clint_bus_if clint_bus ();
  plic_bus_if plic_bus ();
  wdt_bus_if wdt_bus ();
  rapt_router router (.*);
  rapt_plic plic (
      .clock,
      .reset,
      .plic_bus
  );
  `include "tb_common.svh"
  int scenario = 0, reads = 0, writes = 0;
  always @(posedge clock)
    if (!reset) begin
      if (plic_bus.ar_commit) reads++;
      if (plic_bus.wvalid) writes++;
    end
  task automatic write_reg(input int offset, input logic [31:0] value, input int mask);
    int lane, before_count;
    lane=offset%WB;
    before_count=writes;
    core_axi.awaddr=Base+XLEN'(offset);
    core_axi.awvalid=1;
    core_axi.awid=5;
    core_axi.awsize=2;
    core_axi.wdata=XLEN'(value)<<(lane*8);
    core_axi.wstrb=WB'(mask)<<lane;
    core_axi.wvalid=1;
    #1;
    check(core_axi.awready && !core_axi.wready, "PLIC AW/W phase mismatch");
    tick(1);
    core_axi.awvalid=0;
    core_axi.awaddr=0;
    #1;
    check(core_axi.wready, "PLIC W stalled");
    tick(1);
    core_axi.wvalid = 0;
    check(core_axi.bvalid && core_axi.bid == 5 && core_axi.bresp == 0, "PLIC B ownership");
    tick(3);
    check(writes == before_count + 1 && core_axi.bvalid, "PLIC repeated write under B stall");
    core_axi.bready = 1;
    tick(1);
    core_axi.bready = 0;
  endtask
  task automatic read_reg(input int offset, output logic [31:0] value);
    logic [XLEN-1:0] held;
    int lane, before_count;
    lane=offset%WB;
    before_count=reads;
    core_axi.araddr=Base+XLEN'(offset);
    core_axi.arvalid=1;
    core_axi.arid=9;
    core_axi.arsize=2;
    #1;
    check(core_axi.arready, "PLIC AR stalled");
    tick(1);
    core_axi.arvalid=0;
    core_axi.araddr=0;
    check(core_axi.rvalid && core_axi.rid == 9 && core_axi.rlast && core_axi.rresp == 0,
          "PLIC R ownership");
    held=core_axi.rdata;
    value=32'(held>>(lane*8));
    tick(3);
    check(core_axi.rvalid && core_axi.rdata == held && reads == before_count + 1,
          "PLIC read side effect repeated under R stall");
    core_axi.rready = 1;
    tick(1);
    core_axi.rready = 0;
  endtask
  logic [31:0] value, expected;
  initial begin
    if ($value$plusargs("CASE=%d", scenario)) begin
    end
    core_axi.arvalid=0;
    core_axi.araddr=0;
    core_axi.arid=0;
    core_axi.arlen=0;
    core_axi.arsize=0;
    core_axi.arburst=1;
    core_axi.arcache=0;
    core_axi.rready=0;
    core_axi.awvalid=0;
    core_axi.awaddr=0;
    core_axi.awid=0;
    core_axi.awlen=0;
    core_axi.awsize=0;
    core_axi.awburst=1;
    core_axi.awcache=0;
    core_axi.wvalid=0;
    core_axi.wdata=0;
    core_axi.wstrb=0;
    core_axi.wlast=1;
    core_axi.bready=0;
    offchip_axi.arready=0;
    offchip_axi.awready=0;
    offchip_axi.wready=0;
    offchip_axi.rvalid=0;
    offchip_axi.rdata=0;
    offchip_axi.rid=0;
    offchip_axi.rresp=0;
    offchip_axi.rlast=1;
    offchip_axi.bvalid=0;
    offchip_axi.bid=0;
    offchip_axi.bresp=0;
    clint_bus.rdata=0;
    clint_bus.timer_int=0;
    clint_bus.sw_int=0;
    clint_bus.mtime_value=0;
    plic_bus.ext_irq=0;
    tick(3);
    reset = 0;
    tick(1);
    case (scenario)
      0: begin
        write_reg(4, 5, 15);
        write_reg(4, 3, 0);
        read_reg(4, value);
        check(value == 5, "zero WSTRB changed PLIC priority");
      end
      1: begin
        write_reg(4, 2, 15);
        write_reg('h2000, 2, 15);
        write_reg('h200000, 7, 15);
        write_reg('h1000, 2, 15);
        tick(2);
        check(!plic_bus.meip[0], "threshold did not mask notification");
        read_reg('h200004, value);
        check(value == 1, "threshold incorrectly masked claim");
      end
      2, 3, 5: begin
        write_reg(4, 2, 15);
        write_reg('h2000, 2, 15);
        write_reg('h1000, 2, 15);
        read_reg('h200004, value);
        check(value == 1, "initial claim failed");
        if (scenario == 2) write_reg('h200004, 33, 15);
        else if (scenario == 3) write_reg('h201004, 1, 15);
        else write_reg('h200004, 1, 0);
        write_reg('h1000, 2, 15);
        read_reg('h1000, value);
        check(value == 0, "invalid or masked completion released gateway");
        write_reg('h200004, 1, 15);
        write_reg('h1000, 2, 15);
        read_reg('h200004, value);
        check(value == 1, "valid completion did not release gateway");
      end
      4: begin
        for (int mask = 0; mask < 16; mask++) begin
          write_reg('h2000, 32'haa55ccfe, 15);
          expected = 32'haa55ccfe;
          write_reg('h2000, 32'h55aa3300, mask);
          for (int b = 0; b < 4; b++)
          if ((mask & (1 << b)) != 0) expected[b*8+:8] = 8'(32'h55aa3300 >> (b * 8));
          read_reg('h2000, value);
          check(value == expected, "PLIC enable changed unselected bytes");
        end
      end
      6: begin
        // Completion authorization follows the selected context's enable bit,
        // not an implicit binding to the context that performed the claim.
        write_reg(4, 2, 15);
        write_reg('h2000, 2, 15);
        write_reg('h2080, 2, 15);
        write_reg('h1000, 2, 15);
        read_reg('h200004, value);
        check(value == 1, "initial cross-context claim failed");
        write_reg('h201004, 1, 15);
        write_reg('h1000, 2, 15);
        read_reg('h201004, value);
        check(value == 1, "enabled cross-context completion did not release gateway");
        read_reg('h200004, value);
        check(value == 0, "cross-context claim did not consume pending source");
      end
      default: $fatal(1,"unknown CASE");
    endcase
    $display("PASS: actual router/PLIC contract XLEN=%0d CASE=%0d", XLEN, scenario);
    $finish;
  end
endmodule

// ---- tb_clint ----
module tb_clint;
  localparam int XLEN = 32;
  localparam logic [XLEN-1:0] Msip = 32'h0200_0000;
  localparam logic [XLEN-1:0] Mtimecmp = 32'h0200_4000;
  localparam logic [XLEN-1:0] Mtime = 32'h0200_bff8;

  logic clock = 1'b0;
  logic reset = 1'b1;
  clint_bus_if #(.XLEN(XLEN)) clint_bus ();

  rapt_clint #(
      .XLEN(XLEN),
      .MTIME_DIV(3)
  ) dut (
      .stop_time_i(1'b0),
      .clock(clock),
      .reset(reset),
      .clint_bus(clint_bus)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic write_reg(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data);
    begin
      clint_bus.awaddr = addr;
      clint_bus.wdata = data;
      clint_bus.wvalid = 1'b1;
      tick(1);
      clint_bus.wvalid = 1'b0;
    end
  endtask

  task automatic read_reg(input logic [XLEN-1:0] addr, output logic [XLEN-1:0] data);
    begin
      clint_bus.araddr = addr;
      #1;
      data = clint_bus.rdata;
    end
  endtask

  initial begin
    logic [XLEN-1:0] data;
    logic [63:0] deadline;

    clint_bus.araddr = '0;
    clint_bus.awaddr = '0;
    clint_bus.wdata = '0;
    clint_bus.wstrb = '1;
    clint_bus.wvalid = 1'b0;

    tick(2);
    reset = 1'b0;
    read_reg(Mtime, data);
    check(data == 32'd0, "mtime was not zero after reset");
    tick(2);
    read_reg(Mtime, data);
    check(data == 32'd0, "mtime advanced before MTIME_DIV cycles");
    tick(1);
    read_reg(Mtime, data);
    check(data == 32'd1, "mtime did not advance on MTIME_DIV boundary");

    write_reg(Mtimecmp + 32'd4, 32'h1234_5678);
    write_reg(Mtimecmp, 32'h9abc_def0);
    read_reg(Mtimecmp, data);
    check(data == 32'h9abc_def0, "mtimecmp low-half readback mismatch");
    read_reg(Mtimecmp + 32'd4, data);
    check(data == 32'h1234_5678, "mtimecmp high-half readback mismatch");
    check(!clint_bus.timer_int, "future mtimecmp asserted timer interrupt");

    deadline = dut.mtime + 64'd3;
    write_reg(Mtimecmp + 32'd4, 32'hffff_ffff);
    write_reg(Mtimecmp, deadline[31:0]);
    write_reg(Mtimecmp + 32'd4, deadline[63:32]);
    while (dut.mtime < deadline) begin
      check(!clint_bus.timer_int, "timer interrupt asserted before mtimecmp");
      tick(1);
    end
    check(clint_bus.timer_int, "timer interrupt did not assert at mtimecmp");

    write_reg(Mtimecmp + 32'd4, 32'hffff_ffff);
    check(!clint_bus.timer_int, "moving mtimecmp forward did not clear timer interrupt");

    write_reg(Msip, 32'd1);
    check(clint_bus.sw_int, "MSIP write did not assert software interrupt");
    read_reg(Msip, data);
    check(data == 32'd1, "MSIP readback mismatch");
    write_reg(Msip, 32'd0);
    check(!clint_bus.sw_int, "clearing MSIP did not clear software interrupt");

    $display("PASS: CLINT divider, mtimecmp, timer boundary, and MSIP semantics");
    $finish;
  end
endmodule

// ---- tb_clint_csr_time ----
module tb_clint_csr_time;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [63:0] Deadline = 64'h0000000200000000;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  clint_bus_if clint_bus ();
  rou_csr_if rou_csr ();
  exu_csr_if exu_csr ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  rapt_clint #(
      .MTIME_DIV(3)
  ) clint (
      .stop_time_i(1'b0),
      .clock,
      .reset,
      .clint_bus
  );
  rapt_csr csr_dut (
      .clock,
      .reset,
      .hart_id_i('0),
      .mtime_i(clint_bus.mtime_value),
      .rou_csr,
      .exu_csr,
      .csr_bcast,
      .pmp_update,
      .timer_irq_i(clint_bus.timer_int),
      .sw_irq_i(clint_bus.sw_int),
      .m_ext_irq_i(1'b0),
      .s_ext_irq_i(1'b0),
`ifdef RAPT_V_EXTENSION
      .vector_dirty_i(1'b0),
      .vector_fp_dirty_i(1'b0),
`endif
      .store_error_i(1'b0),
      .store_error_addr_i('0),
      .store_error_strb_i('0),
      .s_int_pending(),
      .s_int_cause()
  );
  `include "tb_common.svh"
  task automatic clear_commit;
    rou_csr.valid=0;
    rou_csr.retire_count=0;
    rou_csr.fence_retired=0;
    rou_csr.csr_wen=0;
    rou_csr.csr_wdata=0;
    rou_csr.csr_addr=0;
    rou_csr.pc=0;
    rou_csr.ecall=0;
    rou_csr.ebreak=0;
    rou_csr.mret=0;
    rou_csr.sret=0;
    rou_csr.trap=0;
    rou_csr.tval=0;
    rou_csr.tval2=0;
    rou_csr.htinst=0;
    rou_csr.explicit_guest_trap=0;
    rou_csr.cause=0;
    rou_csr.fp_flags_valid=0;
    rou_csr.fp_flags=0;
    rou_csr.fp_dirty=0;
  endtask
  task automatic csr_write(input logic [11:0] addr, input logic [XLEN-1:0] data);
    @(negedge clock);
    rou_csr.valid=1;
    rou_csr.csr_wen=1;
    rou_csr.csr_addr=addr;
    rou_csr.csr_wdata=data;
    tick(1);
    clear_commit();
  endtask
  task automatic mmio_write(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                            input logic [XLEN/8-1:0] mask);
    @(negedge clock);
    clint_bus.awaddr=addr;
    clint_bus.wdata=data;
    clint_bus.wstrb=mask;
    clint_bus.wvalid=1;
    tick(1);
    clint_bus.wvalid = 0;
  endtask
  task automatic write64(input logic [XLEN-1:0] addr, input logic [63:0] data);
    if (XLEN == 32) mmio_write(addr + XLEN'(4), XLEN'(data >> 32), '1);
    mmio_write(addr, XLEN'(data), '1);
  endtask
  task automatic observe_time;
    logic [63:0] snapshot;
    logic expected_irq;
    // All observations below occur between the same two clock edges.
    @(negedge clock);
    snapshot=clint_bus.mtime_value;
    expected_irq=snapshot>=Deadline;
    exu_csr.raddr=`RAPT_CSR_TIME___;
    #1;
    check(exu_csr.rdata == XLEN'(snapshot), "CSR time diverged from writable mtime");
    if (XLEN == 32) begin
      exu_csr.raddr = `RAPT_CSR_TIMEH__;
      #1;
      check(exu_csr.rdata == XLEN'(snapshot >> 32), "CSR timeh diverged from writable mtime");
    end
    exu_csr.raddr = `RAPT_CSR_MIP____;
    #1;
    check(exu_csr.rdata[7] == expected_irq, "MTIP did not follow written mtime");
    check(exu_csr.rdata[5] == expected_irq, "Sstc did not follow shared mtime");
  endtask
  initial begin
    clear_commit();
    exu_csr.raddr=0;
    clint_bus.araddr=0;
    clint_bus.awaddr=0;
    clint_bus.wdata=0;
    clint_bus.wstrb=0;
    clint_bus.wvalid=0;
    tick(3);
    reset = 0;
    tick(1);
    write64(XLEN'('h02004000), Deadline);
    if (XLEN == 64) csr_write(`RAPT_CSR_MENVCFG, XLEN'(1) << 63);
    else begin
      csr_write(`RAPT_CSR_MENVCFGH, XLEN'(1) << 31);
      csr_write(`RAPT_CSR_STIMECMPH, XLEN'(Deadline >> 32));
    end
    csr_write(`RAPT_CSR_STIMECMP, XLEN'(Deadline));
    write64(XLEN'('h0200bff8), 64'h1234567800001111);
    observe_time();
    write64(XLEN'('h0200bff8), 64'h100);
    observe_time();
    write64(XLEN'('h0200bff8), Deadline);
    observe_time();
    write64(XLEN'('h0200bff8), Deadline - 1);
    repeat (5) observe_time();
    write64(XLEN'('h0200bff8), 64'hfffffffffffffffe);
    repeat (5) observe_time();
    mmio_write(XLEN'('h0200bffc), XLEN'('h12345678), (XLEN / 8)'(4'h5));
    observe_time();
    mmio_write(XLEN'('h0200bff8), '0, '0);
    observe_time();
    $display("PASS: real CLINT/CSR shared writable time, rollover and Sstc XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_clint_multihart ----
module tb_clint_multihart;
  localparam int XLEN = `RAPT_XLEN;
  localparam int NHARTS = 4;
  localparam logic [XLEN-1:0] MsipBase = `RAPT_CLINT_MSIP;
  localparam logic [XLEN-1:0] MtimecmpBase = `RAPT_CLINT_MTIMECMP;
  localparam logic [XLEN-1:0] MtimeAddr = `RAPT_BUS_RTC_ADDR;

  logic clock = 1'b0;
  logic reset = 1'b1;

  clint_bus_if #(
      .XLEN  (XLEN),
      .NHARTS(NHARTS)
  ) clint_bus ();

  rapt_clint #(
      .XLEN     (XLEN),
      .MTIME_DIV(1),
      .NHARTS   (NHARTS)
  ) dut (
      .stop_time_i(1'b0),
      .clock    (clock),
      .reset    (reset),
      .clint_bus(clint_bus)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic write_reg(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                           input logic [XLEN/8-1:0] wstrb);
    begin
      clint_bus.awaddr = addr;
      clint_bus.wdata  = data;
      clint_bus.wstrb  = wstrb;
      clint_bus.wvalid = 1'b1;
      tick(1);
      clint_bus.wvalid = 1'b0;
    end
  endtask

  task automatic read_reg(input logic [XLEN-1:0] addr, output logic [XLEN-1:0] data);
    begin
      clint_bus.araddr = addr;
      #1;
      data = clint_bus.rdata;
    end
  endtask

  task automatic write64(input logic [XLEN-1:0] addr, input logic [63:0] data);
    begin
      if (XLEN == 64) begin
        write_reg(addr, data, 8'hff);
      end else begin
        write_reg(addr + XLEN'(4), data[63:32], 4'hf);
        write_reg(addr, data[31:0], 4'hf);
      end
    end
  endtask

  initial begin
    logic [XLEN-1:0] rdata;
    logic [63:0] base_mtime;

    clint_bus.araddr = '0;
    clint_bus.awaddr = '0;
    clint_bus.wdata  = '0;
    clint_bus.wstrb  = '0;
    clint_bus.wvalid = 1'b0;

    tick(2);
    reset = 1'b0;
    tick(1);

    check(clint_bus.sw_int == 4'b0000, "sw_int non-zero after reset");
    check(clint_bus.timer_int == 4'b0000, "timer_int non-zero after reset");

    // 1. Per-hart 32-bit MSIP writes & readbacks
    for (int h = 0; h < NHARTS; h++) begin
      write_reg(MsipBase + XLEN'(h * 4), XLEN'(1), {{(XLEN / 8 - 4) {1'b0}}, 4'hf});
      check(clint_bus.sw_int[h] == 1'b1, "msip[h] did not assert sw_int[h]");
      for (int o = 0; o < NHARTS; o++) begin
        if (o != h) check(clint_bus.sw_int[o] == 1'b0, "msip[h] aliased to another hart");
      end
      read_reg(MsipBase + XLEN'(h * 4), rdata);
      check(rdata[31:0] == 32'd1, "msip[h] readback mismatch");
      write_reg(MsipBase + XLEN'(h * 4), XLEN'(0), {{(XLEN / 8 - 4) {1'b0}}, 4'hf});
      check(clint_bus.sw_int == 4'b0000, "msip[h] clear failed");
    end

    // 2. RV64 paired 64-bit write to msip[0] and msip[1] simultaneously
    if (XLEN == 64) begin
      write_reg(MsipBase, 64'h0000_0001_0000_0001, 8'hff);
      check(clint_bus.sw_int == 4'b0011, "64-bit paired msip[0..1] write failed");
      read_reg(MsipBase, rdata);
      check(rdata == 64'h0000_0001_0000_0001, "64-bit paired msip[0..1] readback failed");
      write_reg(MsipBase, 64'h0, 8'hff);
      check(clint_bus.sw_int == 4'b0000, "64-bit paired msip[0..1] clear failed");
    end

    // 3. Per-hart mtimecmp deadlines against shared mtime
    base_mtime = clint_bus.mtime_value;
    write64(MtimecmpBase + XLEN'(0 * 8), base_mtime + 64'd20);
    write64(MtimecmpBase + XLEN'(1 * 8), base_mtime + 64'd30);
    write64(MtimecmpBase + XLEN'(2 * 8), base_mtime + 64'd40);
    write64(MtimecmpBase + XLEN'(3 * 8), base_mtime + 64'd50);

    while (clint_bus.mtime_value < base_mtime + 64'd20) tick(1);
    check(clint_bus.timer_int == 4'b0001, "hart 0 timer did not fire first");
    while (clint_bus.mtime_value < base_mtime + 64'd30) tick(1);
    check(clint_bus.timer_int == 4'b0011, "hart 1 timer did not fire second");
    while (clint_bus.mtime_value < base_mtime + 64'd40) tick(1);
    check(clint_bus.timer_int == 4'b0111, "hart 2 timer did not fire third");
    while (clint_bus.mtime_value < base_mtime + 64'd50) tick(1);
    check(clint_bus.timer_int == 4'b1111, "hart 3 timer did not fire fourth");

    // 4. Shared mtime write clears all timers when moved backwards
    write64(MtimeAddr, base_mtime);
    check(clint_bus.timer_int == 4'b0000, "moving shared mtime backwards did not clear timers");

    $display("PASS: multi-hart CLINT (NHARTS=%0d, XLEN=%0d)", NHARTS, XLEN);
    $finish;
  end
endmodule

// ---- tb_clint_strobe ----
module tb_clint_strobe;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  clint_bus_if #(.XLEN(XLEN)) clint_bus ();
  rapt_clint #(
      .XLEN(XLEN),
      .MTIME_DIV(3)
  ) dut (
      .stop_time_i(1'b0),
      .*
  );
  `include "tb_common.svh"

  task automatic write_reg(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                           input logic [Bytes-1:0] strobes);
    clint_bus.awaddr = addr;
    clint_bus.wdata = data;
    clint_bus.wstrb = strobes;
    clint_bus.wvalid = 1;
    tick(1);
    clint_bus.wvalid = 0;
  endtask

  initial begin
    logic [63:0] expected, payload;
    clint_bus.araddr = 0;
    clint_bus.awaddr = 0;
    clint_bus.wdata = 0;
    clint_bus.wstrb = 0;
    clint_bus.wvalid = 0;
    tick(2);
    reset = 0;
    tick(1);
    // Every mask, including zero, for the low register and the +4 alias.
    for (int half = 0; half < 2; half++) begin
      for (int mask = 0; mask < (1 << Bytes); mask++) begin
        write_reg(XLEN'('h02004000), '1, '1);
        write_reg(XLEN'('h02004004), '1, '1);
        expected = '1;
        payload = 64'h0123456789abcdef ^ (64'(mask) << 16);
        write_reg(XLEN'('h02004000) + XLEN'(half) * XLEN'(4), XLEN'(payload), Bytes'(mask));
        for (int b = 0; b < Bytes; b++)
        if ((mask & (1 << b)) != 0 && (half == 0 || b < 4))
          expected[half*32+b*8+:8] = payload[b*8+:8];
        clint_bus.araddr = XLEN'('h02004000);
        #1;
        check(clint_bus.rdata == XLEN'(expected), "low read lost unselected byte");
        clint_bus.araddr = XLEN'('h02004004);
        #1;
        check(clint_bus.rdata == XLEN'(expected[63:32]), "high alias or byte mask mismatch");
      end
    end
    // MSIP must ignore writes whose byte-zero strobe is clear.
    write_reg(XLEN'('h02000000), XLEN'(1), '1);
    write_reg(XLEN'('h02000000), '0, ~Bytes'(1));
    check(clint_bus.sw_int, "masked MSIP write changed interrupt");
    write_reg(XLEN'('h02000000), '0, Bytes'(1));
    check(!clint_bus.sw_int, "enabled MSIP write did not clear interrupt");
    $display("PASS: CLINT byte masks and high alias XLEN=%0d masks=%0d", XLEN, 2 * (1 << Bytes));
    $finish;
  end
endmodule

// ---- tb_plic_gateway ----
module tb_plic_gateway;
  localparam int XLEN = 32;
  localparam logic [XLEN-1:0] PlicBase = 32'h0c00_0000;
  localparam logic [XLEN-1:0] Pending = PlicBase + 32'h0000_1000;
  localparam logic [XLEN-1:0] EnableM = PlicBase + 32'h0000_2000;
  localparam logic [XLEN-1:0] ThresholdM = PlicBase + 32'h0020_0000;
  localparam logic [XLEN-1:0] ClaimM = ThresholdM + 32'h4;

  logic clock = 1'b0;
  logic reset = 1'b1;
  plic_bus_if #(.XLEN(XLEN)) plic_bus ();

  rapt_plic #(
      .XLEN(XLEN)
  ) dut (
      .clock(clock),
      .reset(reset),
      .plic_bus(plic_bus)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic write_reg(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data);
    begin
      plic_bus.awaddr = addr;
      plic_bus.wdata = data;
      plic_bus.wstrb = '1;
      plic_bus.wvalid = 1'b1;
      tick(1);
      plic_bus.wvalid = 1'b0;
    end
  endtask

  task automatic claim(output logic [XLEN-1:0] id);
    begin
      plic_bus.araddr = ClaimM;
      #1;
      id = plic_bus.rdata;
      plic_bus.ar_commit = 1'b1;
      tick(1);
      plic_bus.ar_commit = 1'b0;
    end
  endtask

  initial begin
    logic [XLEN-1:0] id;

    plic_bus.ext_irq = '0;
    plic_bus.araddr = '0;
    plic_bus.ar_commit = 1'b0;
    plic_bus.awaddr = '0;
    plic_bus.wdata = '0;
    plic_bus.wvalid = 1'b0;

    tick(2);
    reset = 1'b0;
    tick(1);

    write_reg(PlicBase + 32'h4, 32'd3);
    write_reg(PlicBase + 32'h8, 32'd3);
    write_reg(EnableM, 32'h0000_0006);
    write_reg(ThresholdM, 32'd0);

    // Equal-priority pending sources must claim the lowest source ID first.
    write_reg(Pending, 32'h0000_0006);
    claim(id);
    check(id == 32'd1, "equal-priority tie did not select the lowest source ID");
    write_reg(ClaimM, id);
    claim(id);
    check(id == 32'd2, "second pending source was not claimable");
    write_reg(ClaimM, id);

    // A level request is consumed once and cannot pass its gateway again
    // until software completes the claimed ID.
    plic_bus.ext_irq[1] = 1'b1;
    tick(2);
    claim(id);
    check(id == 32'd1, "level request did not become claimable");
    tick(3);
    plic_bus.araddr = Pending;
    #1;
    check(!plic_bus.rdata[1], "level request re-pended before completion");

    // Completing another ID must not reopen source 1's gateway.
    write_reg(ClaimM, 32'd2);
    tick(2);
    check(!plic_bus.rdata[1], "wrong completion ID reopened the gateway");

    // Completing source 1 reopens its gateway. Because the input remains
    // asserted, a fresh request must become pending.
    write_reg(ClaimM, 32'd1);
    tick(2);
    check(plic_bus.rdata[1], "held level request did not re-pend after completion");

    // Once the device deasserts, claim+complete must leave the source idle.
    plic_bus.ext_irq[1] = 1'b0;
    claim(id);
    check(id == 32'd1, "re-pended level request returned the wrong ID");
    write_reg(ClaimM, id);
    tick(3);
    plic_bus.araddr = Pending;
    #1;
    check(!plic_bus.rdata[1], "deasserted source remained pending after completion");

    // Priority equal to threshold is not deliverable; strictly greater is.
    write_reg(Pending, 32'h0000_0002);
    write_reg(ThresholdM, 32'd3);
    tick(2);
    check(!plic_bus.meip[0], "priority equal to threshold asserted MEIP");
    write_reg(ThresholdM, 32'd2);
    tick(2);
    check(plic_bus.meip[0], "priority above threshold did not assert MEIP");

    $display("PASS: PLIC gateway, claim/complete, priority, and threshold semantics");
    $finish;
  end
endmodule

// ---- tb_plic_network ----
// Real router + PLIC, with the MAC's queue-nonempty/latched-TX IRQ contract.
// This deliberately does not model the PHY, packet SRAM, or CPU instruction issue.
module tb_plic_network;
  localparam int XLEN = `RAPT_XLEN;
  localparam int WB = XLEN / 8;
  localparam int Source = 4;
  localparam logic [XLEN-1:0] Base = XLEN'('h0c000000);
  localparam int EnableS = 'h2080;
  localparam int ClaimS = 'h201004;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if core_axi (), offchip_axi ();
  clint_bus_if clint_bus ();
  plic_bus_if plic_bus ();
  wdt_bus_if wdt_bus ();
  rapt_router router (.*);
  rapt_plic plic (
      .clock,
      .reset,
      .plic_bus
  );

  int scenario = 0, accepted_claims = 0, completed = 0;
  int rx_packets = 0;
  bit tx_pending = 0, mac_enabled = 1;
  assign plic_bus.ext_irq = 32'((mac_enabled && (rx_packets != 0 || tx_pending)) << Source);

  task automatic check(input bit condition, input string message);
    if (!condition) $fatal(1, "FAIL: XLEN=%0d CASE=%0d: %s", XLEN, scenario, message);
  endtask
  task automatic tick(input int count = 1);
    repeat (count) @(posedge clock);
    #1;
  endtask

  always @(posedge clock) begin
    if (!reset && plic_bus.ar_commit && plic_bus.araddr == Base + XLEN'(ClaimS)
        && plic_bus.rdata == XLEN'(Source))
      accepted_claims++;
    if (!reset && plic.complete_fire) completed++;
  end

  task automatic write_reg(input int offset, input logic [31:0] value, input int delay_cycles = 0);
    core_axi.awaddr = Base + XLEN'(offset);
    core_axi.awid = 5;
    core_axi.awvalid = 1;
    core_axi.wdata = XLEN'(value) << (8 * (offset % WB));
    core_axi.wstrb = WB'(15) << (offset % WB);
    core_axi.wvalid = 0;
    #1;
    check(core_axi.awready, "write address blocked");
    tick();
    core_axi.awvalid = 0;
    core_axi.awaddr = 0;
    tick(delay_cycles);
    core_axi.wvalid = 1;
    #1;
    check(core_axi.wready, "write data blocked");
    tick();
    core_axi.wvalid = 0;
    tick(delay_cycles);
    check(core_axi.bvalid && core_axi.bid == 5 && core_axi.bresp == 0,
          "write response lost under backpressure");
    core_axi.bready = 1;
    tick();
    core_axi.bready = 0;
  endtask

  task automatic issue_read(input logic [XLEN-1:0] address, input logic [3:0] id);
    core_axi.araddr = address;
    core_axi.arid = id;
    core_axi.arvalid = 1;
    #1;
    check(core_axi.arready, "read address blocked");
    tick();
    core_axi.arvalid = 0;
    core_axi.araddr = 0;
  endtask

  task automatic take_response(input logic [3:0] id, input logic [XLEN-1:0] value,
                               input int delay_cycles = 0);
    repeat (delay_cycles + 1) begin
      check(
          core_axi.rvalid && core_axi.rid == id && core_axi.rdata == value
            && core_axi.rlast && core_axi.rresp == 0,
          $sformatf(
          "response changed/lost: expected id=%0d data=%h, got id=%0d data=%h",
          id,
          value,
          core_axi.rid,
          core_axi.rdata
          ));
      tick();
    end
    core_axi.rready = 1;
    tick();
    core_axi.rready = 0;
  endtask

  task automatic read_reg(input int offset, output logic [31:0] value, input int delay_cycles = 0);
    logic [XLEN-1:0] held;
    issue_read(Base + XLEN'(offset), 9);
    held = core_axi.rdata;
    value = 32'(held >> (8 * (offset % WB)));
    take_response(9, held, delay_cycles);
  endtask

  logic [31:0] value;
  int claims_before;
  initial begin
    if ($value$plusargs("CASE=%d", scenario)) begin
    end
    if ($test$plusargs("TRACE")) begin
      $dumpfile("plic-network.vcd");
      $dumpvars(0, tb_plic_network);
    end
    core_axi.arvalid = 0;
    core_axi.araddr = 0;
    core_axi.arid = 0;
    core_axi.arlen = 0;
    core_axi.arsize = 2;
    core_axi.arburst = 1;
    core_axi.arcache = 0;
    core_axi.rready = 0;
    core_axi.awvalid = 0;
    core_axi.awaddr = 0;
    core_axi.awid = 0;
    core_axi.awlen = 0;
    core_axi.awsize = 2;
    core_axi.awburst = 1;
    core_axi.awcache = 0;
    core_axi.wvalid = 0;
    core_axi.wdata = 0;
    core_axi.wstrb = 0;
    core_axi.wlast = 1;
    core_axi.bready = 0;
    offchip_axi.arready = 1;
    offchip_axi.awready = 0;
    offchip_axi.wready = 0;
    offchip_axi.rvalid = 0;
    offchip_axi.rdata = 0;
    offchip_axi.rid = 0;
    offchip_axi.rresp = 0;
    offchip_axi.rlast = 1;
    offchip_axi.bvalid = 0;
    offchip_axi.bid = 0;
    offchip_axi.bresp = 0;
    clint_bus.rdata = 0;
    clint_bus.timer_int = 0;
    clint_bus.sw_int = 0;
    clint_bus.mtime_value = 0;
    tick(3);
    reset = 0;
    tick();
    write_reg(Source * 4, 1);
    write_reg(EnableS, 1 << Source);
    write_reg('h201000, 0);
    case (scenario)
      0: begin
        // More than the observed 44 interrupts: continuously nonempty RX queue,
        // RX/TX sharing source 4, W delay and both response channels stalled.
        for (int batch = 0; batch < 32; batch++) begin
          rx_packets = 8;
          tx_pending = 1;
          tick(3);
          for (int packet = 0; packet < 8; packet++) begin
            check(plic_bus.seip[0] && !plic_bus.meip[0], "S-mode IRQ missing/misrouted");
            claims_before = accepted_claims;
            read_reg(ClaimS, value, packet % 5);
            check(value == Source && accepted_claims == claims_before + 1,
                  "claim was lost or repeated under R backpressure");
            read_reg(ClaimS, value);
            check(value == 0, "same source claimed twice before completion");
            tx_pending = 0;
            rx_packets--;
            write_reg(ClaimS, Source, (batch + packet) % 7);
            tick(3);
          end
          read_reg(ClaimS, value);
          check(value == 0 && !plic_bus.seip[0], "empty MAC left a pending IRQ");
        end
        check(accepted_claims == 256 && completed == 256, "claim/complete count mismatch");
      end
      1: begin
        // A new packet arrives while the previous source is in service. The
        // low/high transition is not required: completing a held level rearms.
        rx_packets = 1;
        tick(3);
        read_reg(ClaimS, value);
        check(value == Source, "initial claim missing");
        rx_packets = 0;
        tick(2);
        rx_packets = 2;
        tick(2);
        write_reg(EnableS, 0);
        write_reg(ClaimS, Source);
        write_reg(EnableS, 1 << Source);
        read_reg(ClaimS, value);
        check(value == 0, "disabled-context completion incorrectly released source");
        write_reg(ClaimS, Source);
        tick(3);
        read_reg(ClaimS, value);
        check(value == Source, "packet arriving during service was lost");
        // MAC IRQ masking must not erase a PLIC request already admitted.
        mac_enabled = 0;
        write_reg(ClaimS, Source);
        tick(3);
        check(!plic_bus.seip[0], "MAC mask failed");
        mac_enabled = 1;
        tick(3);
        read_reg(ClaimS, value);
        check(value == Source, "MAC unmask did not retrigger queued RX");
        rx_packets = 0;
        write_reg(ClaimS, Source);
        tick(3);
        check(!plic_bus.seip[0], "IRQ remained after queue drain");
      end
      2: begin
        // Linux can poll claim while its previous completion is on W. Before
        // completion the polling read returns zero; the level must re-pend.
        rx_packets = 2;
        tick(3);
        read_reg(ClaimS, value);
        check(value == Source, "initial claim missing");
        core_axi.awaddr = Base + XLEN'(ClaimS);
        core_axi.awvalid = 1;
        tick();
        core_axi.awvalid = 0;
        core_axi.wdata = XLEN'(Source) << (8 * (ClaimS % WB));
        core_axi.wstrb = WB'(15) << (ClaimS % WB);
        core_axi.wvalid = 1;
        issue_read(Base + XLEN'(ClaimS), 9);
        core_axi.wvalid = 0;
        take_response(9, 0, 4);
        core_axi.bready = 1;
        tick();
        core_axi.bready = 0;
        read_reg(ClaimS, value);
        check(value == Source, "completion/read overlap lost the next IRQ");
        rx_packets = 0;
        write_reg(ClaimS, Source);
      end
      3, 4: begin
        // A packet-status read is already offered on R, but the CPU stalls.
        // A later, different-ID PLIC claim must not replace that offered beat.
        core_axi.arlen = scenario == 4 ? 3 : 0;
        issue_read(XLEN'('h11002810), 3);
        core_axi.arlen = 0;
        offchip_axi.rvalid = 1;
        offchip_axi.rid = 3;
        offchip_axi.rdata = XLEN'('h12345678);
        offchip_axi.rlast = scenario == 3;
        tick(2);
        rx_packets = 1;
        tick(3);
        issue_read(Base + XLEN'(ClaimS), 9);
        if (scenario == 3) begin
          take_response(3, XLEN'('h12345678), 4);
        end else begin
          for (int beat = 0; beat < 4; beat++) begin
            offchip_axi.rdata = XLEN'('h12345678 + beat);
            offchip_axi.rlast = beat == 3;
            #1;
            repeat (5) begin
              check(
                  core_axi.rvalid && core_axi.rid == 3
                    && core_axi.rdata == XLEN'('h12345678 + beat)
                    && core_axi.rlast == (beat == 3),
                  "PLIC response interleaved a burst");
              tick();
            end
            core_axi.rready = 1;
            tick();
            core_axi.rready = 0;
          end
        end
        offchip_axi.rvalid = 0;
        take_response(9, XLEN'(Source) << (8 * (ClaimS % WB)), 4);
        rx_packets = 0;
        write_reg(ClaimS, Source);
        check(accepted_claims == 1 && completed == 1, "claim lost behind stalled MAC read");
      end
      5: begin
        // Current W4 disables L2 and the core accepts every R beat. Exercise
        // the corresponding no-backpressure overlap as a separate control.
        rx_packets = 1;
        tick(3);
        issue_read(XLEN'('h11002810), 3);
        core_axi.rready = 1;
        offchip_axi.rvalid = 1;
        offchip_axi.rid = 3;
        offchip_axi.rdata = XLEN'('h12345678);
        #1;
        check(core_axi.rvalid && core_axi.rid == 3 && offchip_axi.rready,
              "ready MAC response did not handshake");
        issue_read(Base + XLEN'(ClaimS), 9);
        offchip_axi.rvalid = 0;
        #1;
        check(
            core_axi.rvalid && core_axi.rid == 9
              && core_axi.rdata == (XLEN'(Source) << (8 * (ClaimS % WB))),
            "claim following ready MAC response was lost");
        tick();
        core_axi.rready = 0;
        rx_packets = 0;
        write_reg(ClaimS, Source);
        check(accepted_claims == 1 && completed == 1, "ready-path claim count mismatch");
      end
      default: $fatal(1, "unknown CASE");
    endcase
    $display("PASS: PLIC network contract XLEN=%0d CASE=%0d claims=%0d completions=%0d", XLEN,
             scenario, accepted_claims, completed);
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "PLIC network test timed out");
  end
endmodule

// ---- tb_dm_multihart ----
`include "rapt_debug_if.svh"

// Multi-hart Debug Module unit test (`NHARTS = 4`).
// Verifies hartsel selection, independent per-hart halt/resume, haltsum0,
// per-hart debug context and held resume across selection changes.
module tb_dm_multihart;
  localparam int XLEN = `RAPT_XLEN;
  localparam int NHARTS = 4;

  localparam logic [6:0] AddrDmcontrol = 7'h10;
  localparam logic [6:0] AddrDmstatus = 7'h11;
  localparam logic [6:0] AddrHaltsum0 = 7'h40;

  logic clock = 1'b0;
  logic reset = 1'b1;
  always #5 clock = ~clock;

  `include "tb_common.svh"

  logic              dmi_req;
  logic              dmi_wr;
  logic [       6:0] dmi_addr;
  logic [      31:0] dmi_wdata;
  logic [      31:0] dmi_rdata;
  logic [       1:0] dmi_resp;

  logic [NHARTS-1:0] halted;
  logic [NHARTS-1:0] haltreq;
  logic [NHARTS-1:0] resumereq;
  logic              ndmreset;
  logic [NHARTS-1:0][XLEN-1:0] halt_pc;
  for (genvar h = 0; h < NHARTS; h++) begin : g_hart
    assign halt_pc[h] = XLEN'(32'h8000_0000 + h * 256);
  end
  rapt_debug_if #(
      .XLEN(XLEN),
      .NHARTS(NHARTS)
  ) debug ();

  logic [  XLEN-1:0] dbg_gpr_rdata;
  logic              dbg_gpr_we;
  logic [       4:0] dbg_gpr_addr;
  logic [  XLEN-1:0] dbg_gpr_wdata;

  rapt_dm #(
      .XLEN  (XLEN),
      .NHARTS(NHARTS),
      .HartMemory(1'b1)
  ) dut (
      .clock             (clock),
      .reset             (reset),
      .dmi_req           (dmi_req),
      .dmi_wr            (dmi_wr),
      .dmi_addr          (dmi_addr),
      .dmi_wdata         (dmi_wdata),
      .dmi_rdata         (dmi_rdata),
      .dmi_resp          (dmi_resp),
      .halted_i          (halted),
      .hart_reset_i      (1'b0),
      .hart_unavailable_i(1'b0),
      .halt_pc_i         (halt_pc),
      .debug             (debug),
      .haltreq_o         (haltreq),
      .resumereq_o       (resumereq),
      .ndmreset_o        (ndmreset),
      .dbg_gpr_rdata_i   (dbg_gpr_rdata),
      .dbg_gpr_we_o      (dbg_gpr_we),
      .dbg_gpr_addr_o    (dbg_gpr_addr),
      .dbg_gpr_wdata_o   (dbg_gpr_wdata),
      .sb_axi_araddr     (),
      .sb_axi_arid       (),
      .sb_axi_arlen      (),
      .sb_axi_arsize     (),
      .sb_axi_arburst    (),
      .sb_axi_arcache    (),
      .sb_axi_arvalid    (),
      .sb_axi_arready    (1'b0),
      .sb_axi_rdata      ('0),
      .sb_axi_rresp      (2'b00),
      .sb_axi_rlast      (1'b0),
      .sb_axi_rvalid     (1'b0),
      .sb_axi_rready     (),
      .sb_axi_awaddr     (),
      .sb_axi_awid       (),
      .sb_axi_awlen      (),
      .sb_axi_awsize     (),
      .sb_axi_awburst    (),
      .sb_axi_awcache    (),
      .sb_axi_awvalid    (),
      .sb_axi_awready    (1'b0),
      .sb_axi_wdata      (),
      .sb_axi_wstrb      (),
      .sb_axi_wlast      (),
      .sb_axi_wvalid     (),
      .sb_axi_wready     (1'b0),
      .sb_axi_bresp      (2'b00),
      .sb_axi_bvalid     (1'b0),
      .sb_axi_bready     ()
  );

  logic cached_ready;
  assign debug.mem_ready = cached_ready;
  assign debug.mem_error = 0;
  assign debug.mem_rdata = XLEN'(32'h1234_5678);
  assign debug.cause = {3'd1, 3'd3, 3'd2, 3'd4};
  assign debug.prv = {2'd3, 2'd0, 2'd1, 2'd3};
  assign debug.fpr_rdata = '0;
  assign debug.csr_supported = 1'b0;
  assign debug.csr_rdata = '0;

  task automatic dmi_write(input logic [6:0] addr, input logic [31:0] data);
    begin
      dmi_req   = 1'b1;
      dmi_wr    = 1'b1;
      dmi_addr  = addr;
      dmi_wdata = data;
      tick(1);
      dmi_req = 1'b0;
      dmi_wr  = 1'b0;
    end
  endtask

  task automatic dmi_read(input logic [6:0] addr, output logic [31:0] data);
    begin
      dmi_req  = 1'b1;
      dmi_wr   = 1'b0;
      dmi_addr = addr;
      #1;
      data = dmi_rdata;
      tick(1);
      dmi_req = 1'b0;
    end
  endtask

  initial begin
    logic [31:0] val;
    cached_ready     = 1'b0;
    dmi_req          = 1'b0;
    dmi_wr           = 1'b0;
    dmi_addr         = '0;
    dmi_wdata        = '0;
    halted           = '0;
    dbg_gpr_rdata    = '0;
    debug.resume_ack = '0;

    tick(3);
    reset = 1'b0;
    tick(1);

    // Activate DM
    dmi_write(AddrDmcontrol, 32'h0000_0001);

    // Select hart 2 and halt it
    dmi_write(AddrDmcontrol, 32'h8002_0001);  // haltreq=1, hartsello=2, dmactive=1
    check(debug.hartsel == 4'd2, "hartsel did not update to 2");
    check(haltreq == 4'b0100, "haltreq_o did not target only hart 2");

    // Simulate hart 2 entering halt
    halted[2] = 1'b1;
    tick(1);
    dmi_read(AddrDmstatus, val);
    check(val[9:8] == 2'b11, "dmstatus did not report hart 2 halted");
    dmi_read(AddrHaltsum0, val);
    check(val == 32'h0000_0004, "haltsum0 did not report bit 2 set");

    // Switch to hart 1 (still running), verify hart 2 stays halted
    dmi_write(AddrDmcontrol, 32'h0001_0001);  // hartsello=1, dmactive=1
    check(debug.hartsel == 4'd1, "hartsel did not update to 1");
    check(haltreq == 4'b0100, "hart 2 sticky halt was lost when switching hartsel");
    dmi_read(AddrDmstatus, val);
    check(val[11:10] == 2'b11 && val[9:8] == 2'b00, "dmstatus did not report hart 1 running");

    // Halt hart 1 as well; haltsum0 should report bits 1 and 2
    dmi_write(AddrDmcontrol, 32'h8001_0001);
    halted[1] = 1'b1;
    tick(1);
    dmi_read(AddrHaltsum0, val);
    check(val == 32'h0000_0006, "haltsum0 did not report harts 1 and 2 halted");

    dmi_write(7'h17, 32'h0022_07b1);
    dmi_read(7'h04, val);
    check(val == 32'h8000_0100, "hart 1 captured the wrong DPC");
    dmi_write(7'h17, 32'h0022_07b0);
    dmi_read(7'h04, val);
    check((val & 'h1c3) == 'h81, "hart 1 trigger cause/privilege");
    dmi_write(7'h04, 'h9005);
    dmi_write(7'h17, 32'h0023_07b0);
    dmi_write(AddrDmcontrol, 32'h0002_0001);
    dmi_write(7'h17, 32'h0022_07b1);
    dmi_read(7'h04, val);
    check(val == 32'h8000_0200, "hart 2 lost its DPC when changing hartsel");
    dmi_write(7'h17, 32'h0022_07b0);
    dmi_read(7'h04, val);
    check((val & 'hb1c7) == 'hc0, "hart 1 DCSR write affected hart 2");
    // Resume hart 2
    dmi_write(AddrDmcontrol, 32'h4002_0001);  // resumereq=1, hartsello=2
    check(debug.resume_valid == 4'b0100, "resume_valid did not assert for hart 2");
    dmi_write(AddrDmcontrol, 32'h0001_0001);
    check(debug.resume_valid == 4'b0100, "switching hartsel lost a pending resume");
    check(debug.resume_prv[5:4] == 0, "hart 2 lost its resume privilege");
    debug.resume_ack = 4'b0100;
    halted[2]        = 1'b0;
    tick(1);
    debug.resume_ack = '0;
    tick(1);
    dmi_write(AddrDmcontrol, 32'h0002_0001);
    dmi_read(AddrDmstatus, val);
    check(val[17:16] == 2'b11 && val[11:10] == 2'b11, "hart 2 did not resume cleanly");
    dmi_read(AddrHaltsum0, val);
    check(val == 32'h0000_0002, "haltsum0 should only report hart 1 halted");

    // The cache transaction retains hart 1 through both selection and deactivation.
    dmi_write(AddrDmcontrol, 32'h0001_0001);
    dmi_write(7'(4 + XLEN / 32), 32'h8000_1000);
    dmi_write(7'h17, 32'h0220_0000);
    check(debug.mem_valid && debug.hartsel == 1, "missing hart 1 cache access");
    dmi_write(AddrDmcontrol, 32'h0002_0001);
    check(debug.hartsel == 1 && !debug.mem_write, "redirected a busy cache access");
    dmi_write(AddrDmcontrol, 0);
    tick(2);
    check(debug.mem_valid && debug.hartsel == 1 && haltreq == 4'b0010,
          "deactivation abandoned hart 1 cache ownership");
    cached_ready = 1;
    tick(2);
    check(!debug.mem_valid && haltreq == 0, "cache response did not release the hart");
    dmi_write(AddrDmcontrol, 1);
    dmi_read(7'h04, val);
    check(val == 0, "cancelled abstract response overwrote the reset data registers");

    $display("PASS: multi-hart Debug Module (NHARTS=%0d, XLEN=%0d)", NHARTS, XLEN);
    $finish;
  end
endmodule

// ---- tb_rtop_dm_reset ----
`include "rapt_debug_if.svh"
`include "rapt.svh"

module tb_rtop_dm_reset #(
    parameter bit ExplicitHalt = 0
);
  localparam int Xlen = `RAPT_XLEN;
  logic clock = 0;
  always #5 clock = ~clock;
  logic reset = 1;
  logic dmi_req = 0, dmi_wr = 0;
  logic [6:0] dmi_addr = 0;
  logic [31:0] dmi_wdata = 0, dmi_rdata;
  logic [1:0] dmi_resp;
  logic halted = 0, commit_fire = 0;
  logic haltreq, resumereq, ndmreset, gpr_we;
  logic [4:0] gpr_addr;
  logic [Xlen-1:0] gpr_wdata;
  rapt_debug_if debug ();
  assign debug.resume_ack = debug.resume_valid;
  assign debug.cause = 3'd3;
  assign debug.prv = 2'd3;
  assign debug.fpr_rdata = '0;
  assign debug.csr_supported = 1'b0;
  assign debug.csr_rdata = '0;
  assign debug.fetch_block = 1'b0;

  rapt_dm #(
      .XLEN(Xlen)
  ) dut (
      .clock(clock),
      .reset(reset),
      .dmi_req(dmi_req),
      .dmi_wr(dmi_wr),
      .dmi_addr(dmi_addr),
      .dmi_wdata(dmi_wdata),
      .dmi_rdata(dmi_rdata),
      .dmi_resp(dmi_resp),
      .halted_i(halted),
      .debug(debug),
      .halt_pc_i(Xlen'(32'h80000000)),
      .haltreq_o(haltreq),
      .resumereq_o(resumereq),
      .ndmreset_o(ndmreset),
      .dbg_gpr_rdata_i('0),
      .dbg_gpr_we_o(gpr_we),
      .dbg_gpr_addr_o(gpr_addr),
      .dbg_gpr_wdata_o(gpr_wdata)
  ,
      .hart_reset_i(1'b0),
      .hart_unavailable_i(1'b0),
      .sb_axi_arready(1'b0),
      .sb_axi_rdata('0),
      .sb_axi_rresp('0),
      .sb_axi_rlast(1'b0),
      .sb_axi_rvalid(1'b0),
      .sb_axi_awready(1'b0),
      .sb_axi_wready(1'b0),
      .sb_axi_bresp('0),
      .sb_axi_bvalid(1'b0)
  );
  task automatic write_dmi(input logic [6:0] addr, input logic [31:0] data);
    @(negedge clock);
    dmi_req = 1;
    dmi_wr = 1;
    dmi_addr = addr;
    dmi_wdata = data;
    @(negedge clock);
    dmi_req = 0;
    dmi_wr  = 0;
  endtask
  initial begin
    repeat (3) @(negedge clock);
    reset = 0;
    write_dmi(7'h10, 32'h1);
    write_dmi(7'h10, 32'h80000001);
    if (!haltreq) $fatal(1, "initial halt request missing");
    halted = 1;
    write_dmi(7'h04, 32'h40000004);
    write_dmi(7'h17, 32'h002307b0);  // access_register: write dcsr.step
    write_dmi(7'h10, 32'h40000001);  // resume with step armed
    repeat (2) @(negedge clock);
    halted = 0;
    if (haltreq) $fatal(1, "single-step did not release halt");
    // Disable before any instruction retires, then re-enable the DM.
    if (!ExplicitHalt) begin
      write_dmi(7'h10, 32'h0);
      repeat (2) @(negedge clock);
      write_dmi(7'h10, 32'h1);
    end
    write_dmi(7'h10, 32'h80000001);
    if (!haltreq) $fatal(1, "pending step suppressed explicit halt (reset=%0d)", !ExplicitHalt);
    $display("PASS: DM cancels pending step RV%0d explicit_halt=%0d", Xlen, ExplicitHalt);
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "timeout");
  end
endmodule

// ---- tb_coherence_hub ----
// Standalone directed + randomized stress test for `rapt_coherence_hub`
// (NHARTS = 4). Verifies:
//   1. Back-invalidation probes reach all sibling harts before wr_rsp returns.
//   2. Golden-memory data consistency across concurrent multi-hart reads/writes.
//   3. CBO.INVAL broadcast to sibling harts.
//   4. Cluster atomic lock mutual exclusion, write isolation, and round-robin fairness.
module tb_coherence_hub;
  localparam int XLEN = `RAPT_XLEN;
  localparam int NHARTS = 4;
  localparam int WordBytes = XLEN / 8;

  logic clock = 1'b0;
  logic reset = 1'b1;
  always #5 clock = ~clock;

  `include "tb_common.svh"

  logic [NHARTS-1:0] rd_req_valid;
  logic [NHARTS-1:0] rd_req_ready;
  logic [       3:0] rd_req_id        [NHARTS];
  logic [  XLEN-1:0] rd_req_addr      [NHARTS];
  logic [       2:0] rd_req_size      [NHARTS];
  logic [       7:0] rd_req_len       [NHARTS];
  logic [       1:0] rd_req_burst     [NHARTS];
  logic [       1:0] rd_req_pbmt      [NHARTS];
  logic [NHARTS-1:0] rd_req_noallocate;
  logic [NHARTS-1:0] rd_req_cacheable;

  logic [NHARTS-1:0] rd_rsp_valid;
  logic [NHARTS-1:0] rd_rsp_ready;
  logic [       3:0] rd_rsp_id        [NHARTS];
  logic [  XLEN-1:0] rd_rsp_data      [NHARTS];
  logic [NHARTS-1:0] rd_rsp_last;
  logic [NHARTS-1:0] rd_rsp_error;

  logic [NHARTS-1:0] wr_req_valid;
  logic [NHARTS-1:0] wr_req_zero;
  logic [NHARTS-1:0] wr_req_ready;
  logic [       3:0] wr_req_id        [NHARTS];
  logic [  XLEN-1:0] wr_req_addr      [NHARTS];
  logic [       2:0] wr_req_size      [NHARTS];
  logic [       1:0] wr_req_pbmt      [NHARTS];
  logic [  XLEN-1:0] wr_req_data      [NHARTS];
  logic [XLEN/8-1:0] wr_req_strb      [NHARTS];

  logic [NHARTS-1:0] wr_rsp_valid;
  logic [NHARTS-1:0] wr_rsp_ready;
  logic [       3:0] wr_rsp_id        [NHARTS];
  logic [NHARTS-1:0] wr_rsp_error;

  logic [NHARTS-1:0] probe_valid;
  logic [  XLEN-1:0] probe_addr       [NHARTS];
  logic [NHARTS-1:0] probe_ready;
  logic [NHARTS-1:0] probe_window;

  logic [NHARTS-1:0] cbo_inval;
  logic [NHARTS-1:0] cbo_stall;
  logic [  XLEN-1:6] cbo_block        [NHARTS];

  logic [NHARTS-1:0] atomic_lock_req;
  logic [NHARTS-1:0] atomic_lock_grant;
  logic              l2_probe_valid;
  logic [  XLEN-1:0] l2_probe_addr;
  logic              l2_probe_ready;
  logic              out_cbo_inval;
  logic [  XLEN-1:6] out_cbo_block;

  mem_link_if #(.XLEN(XLEN)) out_mem ();
  logic out_rd_req_cacheable;

  rapt_coherence_hub #(
      .XLEN  (XLEN),
      .NHARTS(NHARTS)
  ) dut (
      .io_dma_i('0),
      .io_dma_o(),
      .io_mmio_i('0),
      .io_mmio_o(),
      .dma_block_i(1'b0),
      .dma_idle_o(),
      .dma_hold_o(),
      .dma_busy_i(1'b0),
      .dma_probe_o(),
      .dma_release_valid_i(1'b0),
      .dma_release_addr_i('0),
      .dma_release_data_i('0),
      .dma_release_ready_o(),
      .dma_writeback_error_o(),
      .l2_probe_window_i(1'b0),
      .clock                 (clock),
      .reset                 (reset),
      .rd_req_valid_i        (rd_req_valid),
      .rd_req_ready_o        (rd_req_ready),
      .rd_req_id_i           (rd_req_id),
      .rd_req_addr_i         (rd_req_addr),
      .rd_req_size_i         (rd_req_size),
      .rd_req_len_i          (rd_req_len),
      .rd_req_burst_i        (rd_req_burst),
      .rd_req_pbmt_i         (rd_req_pbmt),
      .rd_req_noallocate_i   (rd_req_noallocate),
      .rd_req_cacheable_i    (rd_req_cacheable),
      .rd_rsp_valid_o        (rd_rsp_valid),
      .rd_rsp_ready_i        (rd_rsp_ready),
      .rd_rsp_id_o           (rd_rsp_id),
      .rd_rsp_data_o         (rd_rsp_data),
      .rd_rsp_last_o         (rd_rsp_last),
      .rd_rsp_error_o        (rd_rsp_error),
      .wr_req_valid_i        (wr_req_valid),
      .wr_req_zero_i         (wr_req_zero),
      .wr_req_ready_o        (wr_req_ready),
      .wr_req_id_i           (wr_req_id),
      .wr_req_addr_i         (wr_req_addr),
      .wr_req_size_i         (wr_req_size),
      .wr_req_pbmt_i         (wr_req_pbmt),
      .wr_req_data_i         (wr_req_data),
      .wr_req_strb_i         (wr_req_strb),
      .wr_rsp_valid_o        (wr_rsp_valid),
      .wr_rsp_ready_i        (wr_rsp_ready),
      .wr_rsp_id_o           (wr_rsp_id),
      .wr_rsp_error_o        (wr_rsp_error),
      .probe_valid_o         (probe_valid),
      .probe_addr_o          (probe_addr),
      .probe_ready_i         (probe_ready),
      .probe_window_o        (probe_window),
      .cbo_inval_i           (cbo_inval),
      .cbo_block_i           (cbo_block),
      .cbo_stall_o           (cbo_stall),
      .atomic_lock_req_i     (atomic_lock_req),
      .atomic_lock_grant_o   (atomic_lock_grant),
      .l2_probe_valid_i      (l2_probe_valid),
      .l2_probe_addr_i       (l2_probe_addr),
      .l2_probe_ready_o      (l2_probe_ready),
      .out_cbo_inval_o       (out_cbo_inval),
      .out_cbo_block_o       (out_cbo_block),
      .out_mem               (out_mem),
      .out_rd_req_cacheable_o(out_rd_req_cacheable)
  );

  // Downstream memory model (16 cacheable 64-byte lines at 0x8000_0000..0x8000_03ff)
  logic [XLEN-1:0] golden_mem[128];
  logic            rd_rsp_q;
  logic [     3:0] rd_rsp_id_q;
  logic [XLEN-1:0] rd_rsp_data_q;
  logic            wr_rsp_q;
  logic [     3:0] wr_rsp_id_q;

  // An L2 takes no read while it works on a CBO
  logic            with_l2 = 1'b0;
  logic [     4:0] l2_cbo_q;

  assign out_mem.rd_req_ready = !rd_rsp_q && !(with_l2 && (out_cbo_inval || l2_cbo_q != '0));
  assign out_mem.rd_rsp_valid = rd_rsp_q;
  assign out_mem.rd_rsp_id    = rd_rsp_id_q;
  assign out_mem.rd_rsp_data  = rd_rsp_data_q;
  assign out_mem.rd_rsp_last  = 1'b1;
  assign out_mem.rd_rsp_error = 1'b0;

  assign out_mem.wr_req_ready = !wr_rsp_q;
  assign out_mem.wr_rsp_valid = wr_rsp_q;
  assign out_mem.wr_rsp_id    = wr_rsp_id_q;
  assign out_mem.wr_rsp_error = 1'b0;

  always_ff @(posedge clock) begin
    if (reset) l2_cbo_q <= '0;
    else if (out_cbo_inval) l2_cbo_q <= '1;
    else if (l2_cbo_q != '0) l2_cbo_q <= l2_cbo_q - 5'd1;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      rd_rsp_q <= 1'b0;
      wr_rsp_q <= 1'b0;
      for (int i = 0; i < 128; i++) golden_mem[i] <= XLEN'(32'hA000_0000 + i);
    end else begin
      if (out_mem.rd_req_valid && out_mem.rd_req_ready) begin
        automatic
        int
        widx = int'((out_mem.rd_req_addr - XLEN'(32'h8000_0000)) >> $clog2(
            WordBytes
        ));
        rd_rsp_q      <= 1'b1;
        rd_rsp_id_q   <= out_mem.rd_req_id;
        rd_rsp_data_q <= golden_mem[widx & 127];
      end else if (rd_rsp_q && out_mem.rd_rsp_ready) begin
        rd_rsp_q <= 1'b0;
      end

      if (out_mem.wr_req_valid && out_mem.wr_req_ready) begin
        automatic
        int
        widx = int'((out_mem.wr_req_addr - XLEN'(32'h8000_0000)) >> $clog2(
            WordBytes
        ));
        wr_rsp_q    <= 1'b1;
        wr_rsp_id_q <= out_mem.wr_req_id;
        golden_mem[widx & 127] <= out_mem.wr_req_data;
      end else if (wr_rsp_q && out_mem.wr_rsp_ready) begin
        wr_rsp_q <= 1'b0;
      end
    end
  end

  // Per-hart mock L1D caches (16 lines) and 64B sub-line probe trackers
  localparam int LineOffW = $clog2(`RAPT_CACHE_LINE_BYTES);
  localparam int SubLines = (LineOffW < 6) ? (1 << (6 - LineOffW)) : 1;
  logic [15:0] l1d_valid[NHARTS];
  logic [NHARTS-1:0] probe_seen_mask;
  logic [SubLines-1:0] probe_sub_seen[NHARTS];

  always_ff @(posedge clock) begin
    if (reset) begin
      probe_ready     <= '0;
      probe_seen_mask <= '0;
      for (int h = 0; h < NHARTS; h++) begin
        l1d_valid[h]      <= '0;
        probe_sub_seen[h] <= '0;
      end
    end else begin
      for (int h = 0; h < NHARTS; h++) begin
        probe_ready[h] <= probe_valid[h];
        if (probe_valid[h]) begin
          automatic int line = int'((probe_addr[h] - XLEN'(32'h8000_0000)) >> 6) & 15;
          automatic int sub = (SubLines > 1)
              ? int'((probe_addr[h] >> LineOffW) & XLEN'(SubLines - 1)) : 0;
          l1d_valid[h][line]     <= 1'b0;
          probe_seen_mask[h]     <= 1'b1;
          probe_sub_seen[h][sub] <= 1'b1;
        end
      end
    end
  end

  // Invariant: atomic_lock_grant must always be one-hot or zero
  always_ff @(posedge clock) begin
    if (!reset) begin
      check($onehot0(atomic_lock_grant), "atomic_lock_grant violated mutual exclusion");
    end
  end

  initial begin
    int grants_seen[NHARTS];
    rd_req_valid      = '0;
    rd_req_noallocate = '0;
    rd_req_cacheable  = '1;
    rd_rsp_ready      = '1;
    wr_req_valid      = '0;
    wr_req_zero       = '0;
    wr_rsp_ready      = '1;
    cbo_inval         = '0;
    atomic_lock_req   = '0;
    l2_probe_valid    = 1'b0;
    l2_probe_addr     = '0;
    for (int h = 0; h < NHARTS; h++) begin
      rd_req_id[h]    = 4'd2;
      rd_req_addr[h]  = '0;
      rd_req_size[h]  = 3'($clog2(WordBytes));
      rd_req_len[h]   = 8'd0;
      rd_req_burst[h] = 2'b01;
      rd_req_pbmt[h]  = 2'b00;
      wr_req_id[h]    = 4'd2;
      wr_req_addr[h]  = '0;
      wr_req_size[h]  = 3'($clog2(WordBytes));
      wr_req_pbmt[h]  = 2'b00;
      wr_req_data[h]  = '0;
      wr_req_strb[h]  = '1;
      cbo_block[h]    = '0;
      grants_seen[h]  = 0;
    end

    tick(3);
    reset = 1'b0;
    tick(1);

    // 1. Verify cacheable write from hart 0 probes harts 1, 2, 3 before wr_rsp[0]
    for (int h = 0; h < NHARTS; h++) l1d_valid[h][3] = 1'b1;
    probe_seen_mask = '0;
    wr_req_valid[0] = 1'b1;
    wr_req_addr[0]  = XLEN'(32'h8000_00c0);  // line 3
    wr_req_data[0]  = XLEN'(32'hDEAD_BEEF);
    wr_req_id[0]    = 4'd5;
    #1;
    while (!wr_req_ready[0]) tick(1);
    tick(1);
    wr_req_valid[0] = 1'b0;
    #1;
    while (!wr_rsp_valid[0]) tick(1);
    check(wr_rsp_id[0] == 4'd5, "wr_rsp_id mismatch for hart 0");
    if (probe_seen_mask != 4'b1110) begin
      $display("DEBUG: probe_seen_mask=%b wr_is_cacheable=%b addr=0x%x", probe_seen_mask,
               dut.wr_is_cacheable_q, dut.wr_addr_q);
    end
    check(probe_seen_mask == 4'b1110, "write from hart 0 did not probe all sibling harts");
    check(l1d_valid[0][3] == 1'b1, "writer hart 0 was unexpectedly invalidated");
    check(l1d_valid[1][3] == 1'b0 && l1d_valid[2][3] == 1'b0 && l1d_valid[3][3] == 1'b0,
          "sibling L1Ds were not invalidated by write probe");
    tick(1);

    // 2. Verify CBO.INVAL from hart 2 probes all SubLines on harts 0, 1, 3
    for (int h = 0; h < NHARTS; h++) begin
      l1d_valid[h][5]   = 1'b1;
      probe_sub_seen[h] = '0;
    end
    probe_seen_mask = '0;
    cbo_inval[2]    = 1'b1;
    cbo_block[2]    = (XLEN-6)'(32'h8000_0140 >> 6);  // line 5
    tick(1);
    cbo_inval[2] = 1'b0;
    tick(SubLines * 4 + 2);
    check(probe_seen_mask == 4'b1011, "CBO.INVAL from hart 2 did not probe harts 0, 1, 3");
    check(l1d_valid[0][5] == 1'b0 && l1d_valid[1][5] == 1'b0 && l1d_valid[3][5] == 1'b0,
          "sibling L1Ds were not invalidated by CBO.INVAL");
    for (int h = 0; h < NHARTS; h++) begin
      if (h != 2) begin
        check(probe_sub_seen[h] == '1,
              "CBO.INVAL did not probe every cache sub-line of the 64B block");
      end
    end

    // 3. Verify atomic lock mutual exclusion, write blocking, and round-robin fairness
    atomic_lock_req = 4'b1111;
    for (int round = 0; round < 8; round++) begin
      automatic int owner = -1;
      tick(1);
      for (int h = 0; h < NHARTS; h++) begin
        if (atomic_lock_grant[h]) owner = h;
      end
      check(owner >= 0, "atomic lock was not granted when all harts requested");
      grants_seen[owner]++;
      // Non-owner write must be blocked while owner holds lock
      wr_req_valid[(owner + 1) % NHARTS] = 1'b1;
      wr_req_addr[(owner + 1) % NHARTS]  = XLEN'(32'h8000_0000);
      tick(2);
      check(!wr_req_ready[(owner+1)%NHARTS], "non-owner write bypassed atomic lock");
      wr_req_valid[(owner + 1) % NHARTS] = 1'b0;
      // Release lock for this owner
      atomic_lock_req[owner] = 1'b0;
      tick(1);
      atomic_lock_req[owner] = 1'b1;
    end
    atomic_lock_req = 4'b0000;
    for (int h = 0; h < NHARTS; h++) begin
      check(grants_seen[h] == 2, "atomic lock round-robin fairness violated");
    end

    // 4. Concurrent multi-hart reads verify ID recovery and data integrity
    for (int h = 0; h < NHARTS; h++) begin
      rd_req_valid[h] = 1'b1;
      rd_req_id[h]    = 4'(8 + h);
      rd_req_addr[h]  = XLEN'(32'h8000_00c0);
    end
    begin
      logic [NHARTS-1:0] req_done = '0;
      logic [NHARTS-1:0] rsp_done = '0;
      int guard = 0;
      while ((req_done != '1 || rsp_done != '1) && guard < 100) begin
        automatic logic [NHARTS-1:0] accepted = rd_req_valid & rd_req_ready;
        automatic logic [NHARTS-1:0] responded = rd_rsp_valid;
        for (int h = 0; h < NHARTS; h++) begin
          if (responded[h]) begin
            check(rd_rsp_id[h] == 4'(8 + h), "read response local ID mismatch");
            check(rd_rsp_data[h] == XLEN'(32'hDEAD_BEEF), "read response data mismatch");
            rsp_done[h] = 1'b1;
          end
        end
        tick(1);
        for (int h = 0; h < NHARTS; h++) begin
          if (accepted[h]) begin
            req_done[h]     = 1'b1;
            rd_req_valid[h] = 1'b0;
          end
        end
        guard++;
      end
      check(req_done == '1 && rsp_done == '1, "concurrent multi-hart reads timed out");
    end

    // 5. Verify CBO.ZERO from hart 1 probes all SubLines of the 64B block on harts 0, 2, 3
    probe_seen_mask = '0;
    for (int h = 0; h < NHARTS; h++) probe_sub_seen[h] = '0;
    wr_req_valid[1] = 1'b1;
    wr_req_zero[1]  = 1'b1;
    wr_req_id[1]    = 4'd6;
    wr_req_addr[1]  = XLEN'(32'h8000_0180);
    while (!wr_req_ready[1]) tick(1);
    tick(1);
    wr_req_valid[1] = 1'b0;
    wr_req_zero[1]  = 1'b0;
    #1;
    while (!wr_rsp_valid[1]) tick(1);
    check(wr_rsp_id[1] == 4'd6, "wr_rsp_id mismatch for hart 1 cbo.zero");
    check(probe_seen_mask == 4'b1101, "CBO.ZERO from hart 1 did not probe harts 0, 2, 3");
    for (int h = 0; h < NHARTS; h++) begin
      if (h != 1) begin
        check(probe_sub_seen[h] == '1,
              "CBO.ZERO did not probe every cache sub-line of the 64B block");
      end
    end
    tick(1);

    // 6. Verify downstream L2 probe broadcasts to ALL harts (0..NHARTS-1) before l2_probe_ready
    probe_seen_mask = '0;
    for (int h = 0; h < NHARTS; h++) l1d_valid[h][7] = 1'b1;
    l2_probe_valid = 1'b1;
    l2_probe_addr  = XLEN'(32'h8000_01c0);  // line 7
    #1;
    while (!l2_probe_ready) tick(1);
    tick(1);
    l2_probe_valid = 1'b0;
    check(probe_seen_mask == 4'b1111, "downstream L2 probe did not broadcast to all 4 harts");
    for (int h = 0; h < NHARTS; h++) begin
      check(l1d_valid[h][7] == 1'b0, "hart L1D was not invalidated by downstream L2 probe");
    end
    tick(1);

    // 7. Verify that repeated CBOs from harts 1, 2, 3 do not starve a write from hart 0
    for (int h = 1; h < NHARTS; h++) cbo_block[h] = (XLEN - 6)'((32'h8000_0200 >> 6) + h);
    for (int locked = 0; locked < 2; locked++) begin
      automatic int guard = 0;
      atomic_lock_req[0] = (locked == 1);
      repeat (20) begin
        cbo_inval = 4'b1110 & ~cbo_stall;
        tick(1);
      end
      wr_req_valid[0] = 1'b1;
      wr_req_addr[0]  = XLEN'(32'h8000_0000);
      cbo_inval       = 4'b1110 & ~cbo_stall;
      #1;
      while (!wr_req_ready[0] && guard < 1000) begin
        tick(1);
        cbo_inval = 4'b1110 & ~cbo_stall;
        #1;
        guard++;
      end
      check(wr_req_ready[0], "repeated CBOs starved a write");
      tick(1);
      wr_req_valid[0]    = 1'b0;
      cbo_inval          = '0;
      #1;
      while (!wr_rsp_valid[0]) tick(1);
      atomic_lock_req[0] = 1'b0;
      tick(400);
    end

    // 8. Verify that no CBO is lost if a hart sends CBOs faster than the hub completes them
    begin
      automatic int sent = 0;
      automatic logic [15:0] started = '0;
      repeat (400) begin
        if (out_cbo_inval) started[out_cbo_block[9:6]] = 1'b1;
        cbo_inval[1] = (sent < 16) && !cbo_stall[1];
        cbo_block[1] = (XLEN-6)'(32'h8000_0400 >> 6) + (XLEN-6)'(sent);
        if (cbo_inval[1]) sent++;
        tick(1);
      end
      cbo_inval = '0;
      check(started == '1, "a CBO was lost");
    end

    // 9. Verify that repeated CBOs from harts 2 and 3 do not starve reads of their block from harts 0 and 1
    tick(400);
    for (int h = 2; h < NHARTS; h++) cbo_block[h] = (XLEN - 6)'(32'h8000_0200 >> 6);
    for (int locked = 0; locked < 2; locked++) begin
      automatic int guard = 0;
      atomic_lock_req[0] = (locked == 1);
      repeat (20) begin
        cbo_inval = 4'b1100 & ~cbo_stall;
        tick(1);
      end
      for (int h = 0; h < 2; h++) begin
        rd_req_valid[h] = 1'b1;
        rd_req_addr[h]  = XLEN'(32'h8000_0200);
      end
      while (rd_req_valid[1:0] != '0 && guard < 1000) begin
        automatic logic [1:0] done;
        cbo_inval = 4'b1100 & ~cbo_stall;
        #1;
        done = rd_req_ready[1:0];
        tick(1);
        rd_req_valid[1:0] &= ~done;
        guard++;
      end
      check(rd_req_valid[1:0] == '0, "repeated CBOs starved a read");
      rd_req_valid       = '0;
      cbo_inval          = '0;
      tick(400);
      atomic_lock_req[0] = 1'b0;
      tick(400);
    end

    // 10. Verify that repeated CBOs of other blocks do not starve a read if the memory takes no read during CBOs.
    // As in the core, a hart sends its CBO one cycle after it has seen cbo_stall low.
    with_l2 = 1'b1;
    for (int h = 1; h < NHARTS; h++) cbo_block[h] = (XLEN - 6)'((32'h8000_0200 >> 6) + h);
    begin
      automatic int guard = 0;
      automatic logic [NHARTS-1:0] next_cbo = '0;
      automatic logic done = 1'b0;
      while (!done && guard < 1000) begin
        cbo_inval = next_cbo;
        rd_req_valid[0] = guard >= 40;
        rd_req_addr[0] = XLEN'(32'h8000_0000);
        #1;
        next_cbo = 4'b1110 & ~cbo_stall & ~cbo_inval;
        done = rd_req_valid[0] && rd_req_ready[0];
        tick(1);
        guard++;
      end
      check(done, "repeated CBOs of other blocks starved a read");
      rd_req_valid[0] = 1'b0;
      cbo_inval       = '0;
      tick(1000);
    end

    $display("PASS: coherence hub (NHARTS=%0d, XLEN=%0d, SubLines=%0d)", NHARTS, XLEN, SubLines);
    $finish;
  end
endmodule

// ---- tb_chip_boot_offer ----
module tb_chip_boot_offer;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1, core_reset = 0;
  always #5 clock = !clock;
  axi4_if #(.XLEN(XLEN)) bus ();
  axi4_if #(.XLEN(XLEN)) backend ();
  wire flash_mode, enable;
  rapt_chip_boot #(
      .XLEN(XLEN)
  ) dut (
      .clock,
      .reset,
      .core_reset_i(core_reset),
      .backend_idle_i(1'b1),
      .flash_mode_o(flash_mode),
      .enable_o(enable),
      .axi(bus),
      .backend
  );

  task automatic tick;
    @(posedge clock);
    #1;
  endtask

  task automatic chip_reset;
    @(negedge clock);
    reset = 1;
    core_reset = 0;
    bus.arvalid = 0;
    bus.awvalid = 0;
    bus.wvalid = 0;
    bus.rready = 1;
    bus.bready = 1;
    backend.arready = 0;
    backend.awready = 0;
    backend.wready = 0;
    backend.rvalid = 0;
    backend.bvalid = 0;
    repeat (3) tick();
    @(negedge clock);
    reset = 0;
  endtask

  task automatic finish_control_write(input logic [1:0] expected_response);
    do @(posedge clock); while (!bus.awready);
    @(negedge clock);
    bus.awvalid = 0;
    bus.wvalid = 1;
    do @(posedge clock); while (!bus.wready);
    @(negedge clock);
    bus.wvalid = 0;
    do @(posedge clock); while (!bus.bvalid);
    if (bus.bresp != expected_response) $fatal(1, "Control response %h", bus.bresp);
    @(negedge clock);
  endtask

  task automatic request_bridge;
    @(negedge clock);
    bus.awaddr = XLEN'(32'h00100808);
    bus.awvalid = 1;
    bus.wdata = 0;
    finish_control_write(0);
    if (dut.requested_q != 0 || !flash_mode) $fatal(1, "Selection applied before reset");
  endtask

  task automatic await_bridge;
    while (flash_mode || !enable) tick();
    if (dut.active_q != 0) $fatal(1, "Reset snapshot lost");
  endtask

  initial begin
    bus.araddr = XLEN'(32'h30000000);
    bus.arid = 1;
    bus.arlen = 0;
    bus.arsize = 2;
    bus.arburst = 1;
    bus.arcache = 0;
    bus.awaddr = XLEN'(32'h00100808);
    bus.awid = 2;
    bus.awlen = 0;
    bus.awsize = 2;
    bus.awburst = 1;
    bus.awcache = 0;
    bus.wdata = 0;
    bus.wstrb = (XLEN / 8)'(15);
    bus.wlast = 1;
    backend.rid = 1;
    backend.rdata = XLEN'(32'h12345678);
    backend.rresp = 0;
    backend.rlast = 1;
    backend.bid = 2;
    backend.bresp = 0;

    chip_reset();
    request_bridge();
    // A local read leaves write preferred, so a late AW would otherwise
    // displace the following stalled external AR even without a reset.
    @(negedge clock);
    bus.araddr = XLEN'(32'h00100808);
    bus.arvalid = 1;
    do @(posedge clock); while (!bus.arready);
    @(negedge clock);
    bus.arvalid = 0;
    do @(posedge clock); while (!bus.rvalid);
    if (bus.rdata != XLEN'(32'h00030000)) $fatal(1, "Pending control lost");
    @(negedge clock);
    bus.araddr = XLEN'(32'h30000000);
    bus.arvalid = 1;
    tick();
    if (!backend.arvalid) $fatal(1, "Read not offered");
    @(negedge clock);
    bus.awvalid = 1;
    repeat (2) begin
      tick();
      if (!backend.arvalid || bus.awready) $fatal(1, "Late AW displaced stalled AR");
    end
    @(negedge clock);
    core_reset = 1;
    repeat (4) begin
      tick();
      if (!backend.arvalid || backend.araddr != XLEN'(32'h30000000)
          || backend.arid != 1 || bus.awready || !flash_mode || !enable)
        $fatal(1, "Stalled AR changed under competing AW/reset");
    end
    @(negedge clock);
    backend.arready = 1;
    @(posedge clock);
    if (!bus.arready) $fatal(1, "Read not accepted");
    @(negedge clock);
    bus.arvalid = 0;
    backend.arready = 0;
    backend.rvalid = 1;
    bus.rready = 0;
    repeat (3) begin
      tick();
      if (!flash_mode || !enable || !bus.rvalid || bus.awready)
        $fatal(1, "Backend switched before stalled R completed");
    end
    @(negedge clock);
    bus.rready = 1;
    @(posedge clock);
    if (bus.rdata != XLEN'(32'h12345678)) $fatal(1, "Read data lost");
    @(negedge clock);
    backend.rvalid = 0;
    // The competing local AW stays valid through the switch and is rejected
    // while reset is held; it must not steal or cancel the earlier AR offer.
    finish_control_write(2);
    await_bridge();

    chip_reset();
    request_bridge();
    @(negedge clock);
    bus.awaddr = XLEN'(32'h30001000);
    bus.awvalid = 1;
    bus.wdata = XLEN'(32'h87654321);
    bus.wvalid = 1;
    tick();
    if (!backend.awvalid) $fatal(1, "Write not offered");
    @(negedge clock);
    bus.araddr = XLEN'(32'h00100808);
    bus.arvalid = 1;
    repeat (2) begin
      tick();
      if (!backend.awvalid || bus.arready) $fatal(1, "Late AR displaced stalled AW");
    end
    @(negedge clock);
    core_reset = 1;
    repeat (4) begin
      tick();
      if (!backend.awvalid || backend.awaddr != XLEN'(32'h30001000)
          || backend.awid != 2 || bus.arready || !flash_mode || !enable)
        $fatal(1, "Stalled AW changed under competing AR/reset");
    end
    @(negedge clock);
    backend.awready = 1;
    @(posedge clock);
    if (!bus.awready) $fatal(1, "Write not accepted");
    @(negedge clock);
    bus.awvalid = 0;
    backend.awready = 0;
    backend.wready = 1;
    @(posedge clock);
    if (!backend.wvalid || backend.wdata != XLEN'(32'h87654321)) $fatal(1, "Write data lost");
    @(negedge clock);
    bus.wvalid = 0;
    backend.wready = 0;
    backend.bvalid = 1;
    bus.bready = 0;
    repeat (3) begin
      tick();
      if (!flash_mode || !enable || !bus.bvalid || bus.arready)
        $fatal(1, "Backend switched before stalled B completed");
    end
    @(negedge clock);
    bus.bready = 1;
    @(posedge clock);
    @(negedge clock);
    backend.bvalid = 0;
    do @(posedge clock); while (!bus.arready);
    @(negedge clock);
    bus.arvalid = 0;
    do @(posedge clock); while (!bus.rvalid);
    if (bus.rresp != 0 || bus.rdata != 0) $fatal(1, "Queued local read lost active control");
    await_bridge();
    $display("PASS: boot router holds stalled AR/AW through arbitration/reset XLEN=%0d", XLEN);
    $finish;
  end

  initial begin
    #100000;
    $fatal(1, "Boot offer test timeout");
  end
endmodule

// ---- tb_chip_router_early_write ----
module tb_chip_router_early_write #(
    parameter int WriteOutstanding = 4
);
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if core_axi (), offchip_axi ();
  clint_bus_if clint_bus ();
  plic_bus_if plic_bus ();
  wdt_bus_if wdt_bus ();
  rapt_router #(.WriteOutstanding(WriteOutstanding)) dut (.*);
  `include "tb_common.svh"
  assign clint_bus.rdata='0;
  assign plic_bus.rdata='0;
  assign wdt_bus.rdata='0;

  task automatic write_case(input int aw_delay, input int w_delay, input logic [1:0] response);
    bit aw_done, w_done;
    int aw_count, w_count;
    aw_done=0;
    w_done=0;
    aw_count=0;
    w_count=0;
    @(negedge clock);
    core_axi.awaddr=XLEN'('h80001000);
    core_axi.awid=7;
    core_axi.awlen=0;
    core_axi.awsize=3'($clog2(XLEN/8));
    core_axi.awburst=1;
    core_axi.awcache=4'he;
    core_axi.awvalid=1;
    core_axi.wdata=XLEN'('h12345678);
    core_axi.wstrb='1;
    core_axi.wlast=1;
    core_axi.wvalid=1;
    for (int cycle = 0; cycle < 20 && !(aw_done && w_done); cycle++) begin
      offchip_axi.awready=cycle>=aw_delay;
      offchip_axi.wready=cycle>=w_delay;
      @(posedge clock);
      if (core_axi.awvalid && core_axi.awready) begin
        aw_done = 1;
        aw_count++;
      end
      if (core_axi.wvalid && core_axi.wready) begin
        w_done = 1;
        w_count++;
      end
      #1;
      if (aw_done) core_axi.awvalid = 0;
      if (w_done) core_axi.wvalid = 0;
      @(negedge clock);
    end
    check(aw_count == 1 && w_count == 1, "AW/W not accepted exactly once");
    offchip_axi.awready=0;
    offchip_axi.wready=0;
    offchip_axi.bid=7;
    offchip_axi.bresp=response;
    offchip_axi.bvalid=1;
    #1;
    repeat (4) begin
      check(core_axi.bvalid && core_axi.bid == 7 && core_axi.bresp == response,
            "B response lost after independent AW/W handshakes");
      check(!offchip_axi.bready, "B consumed while upstream stalled");
      tick(1);
    end
    core_axi.bready = 1;
    #1;
    check(offchip_axi.bready, "B ready not forwarded");
    tick(1);
    core_axi.bready=0;
    offchip_axi.bvalid=0;
    tick(2);
  endtask
  task automatic pipelined_writes;
    // Four AW/W pairs must leave before the first B. IDs and errors remain
    // owned by the offchip path even while the next pair is being offered.
    for (int i = 0; i < WriteOutstanding; i++) begin
      core_axi.awaddr=XLEN'('h80001000+i*64);
      core_axi.awid=4'(i+1);
      core_axi.awvalid=1;
      core_axi.wvalid=1;
      core_axi.wlast=1;
      offchip_axi.awready=1;
      offchip_axi.wready=1;
      #1;
      check(core_axi.awready && core_axi.wready && offchip_axi.awvalid && offchip_axi.wvalid,
            "router serialized offchip AW/W on B");
      tick(1);
      core_axi.awvalid=0;
      core_axi.wvalid=0;
      tick(1);
    end
    // Internal requests cannot bypass pending DDR completion. An internal
    // read may have side effects (PLIC claim), so AR also waits for B drain.
    core_axi.awaddr=XLEN'('h02000000);
    core_axi.awvalid=1;
    core_axi.wvalid=1;
    core_axi.araddr=XLEN'('h0c200004);
    core_axi.arvalid=1;
    repeat (3) begin
      #1;
      check(
          !core_axi.awready && !core_axi.wready && !core_axi.arready
            && !plic_bus.ar_commit && !clint_bus.wvalid,
          "internal MMIO bypassed pending offchip B");
      tick(1);
    end
    core_axi.arvalid=0;
    core_axi.awaddr=XLEN'('h80002000);
    core_axi.awid=9;
    #1;
    check(!core_axi.awready && !core_axi.wready && !offchip_axi.awvalid && !offchip_axi.wvalid,
          "full router window accepted extra AW/W");
    offchip_axi.bid=1;
    offchip_axi.bresp=2;
    offchip_axi.bvalid=1;
    repeat (3) begin
      #1;
      check(core_axi.bvalid && core_axi.bid == 1 && core_axi.bresp == 2 && !offchip_axi.bready,
            "stalled posted B lost ID/error");
      tick(1);
    end
    core_axi.bready = 1;
    tick(1);
    offchip_axi.bvalid = 0;
    #1;
    check(core_axi.awready && core_axi.wready, "B did not release write capacity");
    // The replacement request refills the vacated slot.
    tick(1);
    core_axi.awvalid=0;
    core_axi.wvalid=0;
    for (int i = 1; i < WriteOutstanding + 1; i++) begin
      offchip_axi.bvalid=1;
      offchip_axi.bid=i==WriteOutstanding ? 4'd9 : 4'(i+1);
      offchip_axi.bresp=2'(i);
      #1;
      check(
          core_axi.bvalid && core_axi.bid==offchip_axi.bid
            && core_axi.bresp==offchip_axi.bresp && offchip_axi.bready,
          "posted B route lost response ownership");
      tick(1);
    end
    offchip_axi.bvalid=0;
    // Simultaneous issue/retire must neither lose nor duplicate the remaining
    // response owner. Keep a two-beat payload attached to its AW throughout.
    core_axi.awvalid=1;
    core_axi.awid=10;
    core_axi.awlen=1;
    core_axi.wvalid=1;
    core_axi.wlast=0;
    tick(1);
    core_axi.awvalid = 0;
    #1;
    check(!core_axi.awready && core_axi.wready, "burst W owner released before WLAST");
    core_axi.wlast = 1;
    tick(1);
    core_axi.awvalid=1;
    core_axi.awid=11;
    core_axi.awlen=0;
    offchip_axi.bvalid=1;
    offchip_axi.bid=10;
    offchip_axi.bresp=0;
    #1;
    check(core_axi.awready && core_axi.wready && core_axi.bvalid && core_axi.bid == 10,
          "router cannot issue and retire together");
    tick(1);
    core_axi.awvalid=0;
    core_axi.wvalid=0;
    offchip_axi.bid=11;
    offchip_axi.bresp=3;
    #1;
    check(core_axi.bvalid && core_axi.bid == 11 && core_axi.bresp == 3,
          "simultaneous issue/retire lost final B");
    tick(1);
    offchip_axi.bvalid=0;
    core_axi.bready=0;
    core_axi.awaddr=XLEN'('h02000000);
    core_axi.awid=12;
    core_axi.awvalid=1;
    core_axi.araddr=XLEN'('h0c200004);
    core_axi.arid=11;
    core_axi.arvalid=1;
    core_axi.rready=1;
    #1;
    check(core_axi.awready && core_axi.arready && plic_bus.ar_commit,
          "internal MMIO did not resume after B drain");
    tick(1);
    core_axi.awvalid=0;
    core_axi.arvalid=0;
    core_axi.wvalid=1;
    #1;
    check(core_axi.wready && clint_bus.wvalid, "internal write lost ownership after drain");
    tick(1);
    core_axi.wvalid = 0;
    #1;
    check(core_axi.bvalid && core_axi.bid == 12 && core_axi.bresp == 0,
          "internal B mixed with offchip responses");
    core_axi.bready = 1;
    tick(1);
    core_axi.bready=0;
    core_axi.rready=0;
  endtask
  initial begin
    core_axi.arvalid=0;
    core_axi.rready=0;
    core_axi.awvalid=0;
    core_axi.wvalid=0;
    core_axi.bready=0;
    offchip_axi.arready=0;
    offchip_axi.rvalid=0;
    offchip_axi.rid=0;
    offchip_axi.rdata=0;
    offchip_axi.rlast=0;
    offchip_axi.rresp=0;
    offchip_axi.awready=0;
    offchip_axi.wready=0;
    offchip_axi.bvalid=0;
    offchip_axi.bid=0;
    offchip_axi.bresp=0;
    tick(4);
    reset = 0;
    tick(2);
    write_case(7, 0, 0);
    write_case(0, 7, 2);
    write_case(0, 0, 0);
    write_case(3, 1, 3);
    if (WriteOutstanding > 1) pipelined_writes();
    $display(
        "PASS: router independent AW/W, B ownership, capacity, bursts and MMIO drain RV%0d depth%0d",
        XLEN, WriteOutstanding);
    $finish;
  end
endmodule
