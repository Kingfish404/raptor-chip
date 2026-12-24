`include "rapt.svh"

// Model the read controller's R_IDLE issue and following R_HIT allocation.
module tb_l2_prefetcher;
  localparam int Xlen  = `RAPT_XLEN;
  localparam int Slots = `RAPT_L2_NORMAL_MSHRS;
  typedef logic [Xlen-1:0] addr_t;
  localparam addr_t Base = addr_t'(32'h8000_0000);
  localparam addr_t Last = addr_t'(rapt_pkg::PmemEnd - 64);
  logic clock = 0;
  logic reset = 1;
  logic inval, busy, writing, aw, ready, lookup, evaluate, prefetch, hit, allocated;
  logic secondary, pending, issue;
  logic [7:0] len;
  logic [3:0] id;
  addr_t addr, target;
  logic [Slots-1:0] valid;
  logic [9:0] sets[Slots];

  always #5 clock = ~clock;

  rapt_l2_prefetcher #(
      .XLEN(Xlen),
      .DataW(`RAPT_MEM_DATA_W),
      .L2_LINE_LEN($clog2(512 / `RAPT_MEM_DATA_W)),
      .BoomNormalMshrs(Slots)
  ) dut (
      .clock,
      .reset,
      .cbo_inval_i(inval),
      .cbo_busy_i(busy),
      .any_write_in_flight_i(writing),
      .s_awvalid_i(aw),
      .issue_ready_i(ready),
      .rs_is_hit_i(lookup),
      .r_pf_check_i(evaluate),
      .r_prefetch_i(prefetch),
      .r_hit_i(hit),
      .r_addr_i(addr),
      .r_id_i(id),
      .ms_alloc_invalidate_i(allocated),
      .ms_secondary_accept_i(secondary),
      .s_arlen_i(len),
      .s_araddr_i(addr),
      .s_arid_i(id),
      .ms_slot_valid_i(valid),
      .ms_set_i(sets),
      .pf_pending_o(pending),
      .pf_addr_o(target),
      .pf_issue_o(issue)
  );

  `include "tb_common.svh"

  task automatic demand(input addr_t a, input bit is_hit, input bit fetch);
    addr = a;
    id = fetch ? 4'd1 : 4'd2;
    lookup = 1;
    evaluate = 1;
    hit = is_hit;
    tick(1);
    lookup = 0;
    evaluate = 0;
    hit = 0;
  endtask

  task automatic merge(input addr_t a, input logic [7:0] beats_m1);
    addr = a;
    len = beats_m1;
    secondary = 1;
    tick(1);
    secondary = 0;
  endtask

  task automatic take(input addr_t expected, input bit accept);
    ready = 1;
    #1;
    repeat (4) if (!issue) tick(1);
    check(issue && pending, $sformatf("missing prefetch %h", expected));
    check(target == expected, $sformatf("expected %h, got %h", expected, target));
    addr = target;
    tick(1);
    ready = 0;
    lookup = 1;
    prefetch = 1;
    allocated = accept;
    tick(1);
    allocated = 0;
    prefetch = 0;
    lookup = 0;
  endtask

  task automatic quiet();
    ready = 1;
    #1;
    repeat (6) begin
      check(!issue, $sformatf("unexpected prefetch %h", target));
      tick(1);
    end
    ready = 0;
  endtask

  task automatic flush();
    inval = 1;
    quiet();
    inval = 0;
    check(!pending, "CBO did not clear pending work");
  endtask

  initial begin
    {inval, busy, writing, aw, ready, lookup, evaluate, prefetch, hit, allocated, secondary} = '0;
    addr = '0;
    len = '0;
    id = '0;
    valid = '0;
    for (int s = 0; s < Slots; s++) sets[s] = '0;
    tick(2);
    reset = 0;

    // Interleave four data streams. Each second demand ends a physical page.
    for (int s = 0; s < 4; s++) demand(Base + addr_t'(s * 8192 + 3968), 0, 0);
    quiet();
    for (int s = 0; s < 4; s++) demand(Base + addr_t'(s * 8192 + 4092), 0, 0);
    for (int d = 0; d < 2; d++)
    for (int s = 0; s < 4; s++) take(Base + addr_t'(s * 8192 + 4096 + d * 64), 1);
    quiet();
    flush();

    // Exact secondary credit grows the window, a later hit grows it again.
    // The overlapping suffix must not be requested twice.
    demand(Base, 0, 1);
    take(Base + 64, 1);
    take(Base + 128, 1);
    merge(Base + 64, 0);
    merge(Base + 65536 + 64, 7);
    quiet();
    merge(Base + 64, 7);
    take(Base + 192, 1);
    take(Base + 256, 1);
    quiet();
    demand(Base + 128, 1, 1);
    take(Base + 320, 1);
    take(Base + 384, 1);
    quiet();
    // At degree four each useful demand adds just one line, even as the
    // low two line bits used for allocation credit wrap.
    demand(Base + 192, 1, 1);
    take(Base + 448, 1);
    quiet();
    // A miss on a previously allocated line cuts the window back to two.
    demand(Base + 256, 0, 1);
    quiet();
    demand(Base + 320, 1, 1);
    take(Base + 512, 1);
    quiet();
    flush();

    // With two free slots a useful line can sustain degree two but cannot
    // grow the window. Releasing pressure alone must not add a third line.
    demand(Base, 0, 1);
    take(Base + 64, 1);
    take(Base + 128, 1);
    valid = '1;
    valid[1:0] = 0;
    demand(Base + 64, 1, 1);
    take(Base + 192, 1);
    quiet();
    valid = '0;
    quiet();
    flush();

    // A dropped lookup earns no credit, including on an unrelated merge.
    demand(Base, 0, 1);
    take(Base + 64, 0);
    take(Base + 128, 0);
    merge(Base + 64, 7);
    quiet();
    demand(Base + 64, 1, 1);
    take(Base + 192, 1);
    quiet();
    flush();

    // Retain the head through arbitration and writes. Recheck even the
    // highest-numbered slot for conflicts after a stall.
    demand(Base, 0, 1);
    tick(3);
    check(pending && target == Base + 64, "unstable pending line");
    aw = 1;
    quiet();
    aw = 0;
    writing = 1;
    quiet();
    writing = 0;
    valid = '1;
    valid[0] = 0;
    quiet();
    check(pending && target == Base + 64, "last demand slot consumed");
    valid = '0;
    valid[Slots-1] = 1;
    sets[Slots-1] = 10'd1;
    take(Base + 128, 1);
    valid = '0;
    quiet();
    demand(Base + 192, 0, 1);
    tick(1);
    busy = 1;
    quiet();
    busy = 0;
    quiet();

    // A foreground demand overtakes the waiting prefetch.
    demand(Base, 0, 1);
    tick(1);
    demand(Base + 64, 0, 1);
    take(Base + 128, 1);
    take(Base + 192, 1);
    quiet();
    flush();

    demand(addr_t'(32'h1000_0000), 0, 1);
    demand(addr_t'(32'h7fff_ffc0), 0, 1);
    if (Xlen == 64) demand(addr_t'(64'h0010_0000_8000_0000), 0, 1);
    quiet();
    demand(Last - 64, 0, 1);
    take(Last, 1);
    demand(Last, 1, 1);
    quiet();
    if (rapt_pkg::PmemEnd > 64'h1_0000_0000) begin
      demand(addr_t'(32'hffff_ffc0), 0, 1);
      take(addr_t'(64'h1_0000_0000), 1);
      take(addr_t'(64'h1_0000_0040), 1);
      quiet();
    end
    $display("PASS: RV%0d L2 physical streams and %0d normal MSHRs", Xlen, Slots);
    $finish;
  end
endmodule
