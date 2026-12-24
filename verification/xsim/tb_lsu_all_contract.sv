`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// ---- tb_lsu_atomic_contract ----
// ---- tb_lsu_atomic_acquire ----

// A speculative conflict hint may survive combinational cancellation. It
// blocks stale forwarding but never allocates a store or changes committed
// write data; both load ports recover after the cancelled owner is removed.
module tb_lsu_forward_cancel;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = 4;
  `define TB_LSU_MANUAL_FORWARD
  `include "tb_lsu_harness.svh"
  `undef TB_LSU_MANUAL_FORWARD

  task automatic fresh;
    reset = 1'b1;
    init_lsu_inputs(1'b1, 32'h76543210, `RAPT_ALU_LW__);
    tick(3);
    reset = 1'b0;
    tick(1);
  endtask

  task automatic pending_store;
    exu_ioq_bcast.valid = 1'b0;
    exu_ioq_bcast.wen = 1'b1;
    exu_ioq_bcast.tval = XLEN'('h80001000);
    exu_ioq_bcast.sq_waddr = XLEN'('h80001000);
    exu_ioq_bcast.sq_wdata = XLEN'('h55667788);
    exu_ioq_bcast.alu = XLEN == 64 ? `RAPT_SD_WSTRB : `RAPT_SW_WSTRB;
    sq_forward_pending = 1'b1;
    exu_lsu.rvalid = 1'b1;
    exu_lsu.raddr = XLEN'('h80001000);
    exu_lsu.rvalid_b = 1'b1;
    exu_lsu.raddr_b = XLEN'('h80001000);
    lsu_l1d.rready = 1'b1;
    lsu_l1d.rready_b = 1'b1;
  endtask

  task automatic check_pending;
    #1;
    check(!dut.sq_alloc_fire, "conflict hint allocated an unaccepted store");
    check(!lsu_l1d.rvalid && !exu_lsu.rready, "A request escaped the pending younger store");
    check(!lsu_l1d.rvalid_b && !exu_lsu.rready_b, "B request escaped the pending younger store");
  endtask

  initial begin
    fresh();
    exu_ioq_bcast.valid = 1'b1;
    exu_ioq_bcast.wen = 1'b1;
    exu_ioq_bcast.dest = 3;
    exu_ioq_bcast.tval = XLEN'('h80001000);
    exu_ioq_bcast.sq_waddr = XLEN'('h80001000);
    exu_ioq_bcast.sq_wdata = XLEN'('h11223344);
    exu_ioq_bcast.alu = XLEN == 64 ? `RAPT_SD_WSTRB : `RAPT_SW_WSTRB;
    tick(1);
    exu_ioq_bcast.valid = 1'b0;
    rou_lsu.valid = 1'b1;
    rou_lsu.store = 1'b1;
    rou_lsu.dest = 3;
    rou_lsu.sq_vaddr = XLEN'('h80001000);
    tick(1);
    rou_lsu.valid = 1'b0;
    rou_lsu.store = 1'b0;
    pending_store();
    repeat (3) begin
      check_pending();
      check(lsu_l1d.wvalid && lsu_l1d.wdata == XLEN'('h11223344),
            "pending hint changed the committed write");
      tick(1);
    end
    cmu_bcast.ben = 1'b1;
    cmu_bcast.flush_pipe = 1'b1;
    check_pending();
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    cmu_bcast.ben = 1'b0;
    sq_forward_pending = 1'b0;
    exu_ioq_bcast.wen = 1'b0;
    #1;
    check(exu_lsu.rready && exu_lsu.rdata == XLEN'('h11223344) && !lsu_l1d.rvalid,
          "A retained cancelled store data or lost the committed store");
    check(exu_lsu.rready_b && exu_lsu.rdata_b == XLEN'('h11223344) && !lsu_l1d.rvalid_b,
          "B retained cancelled store data or lost the committed store");
    exu_lsu.rvalid = 1'b0;
    exu_lsu.rvalid_b = 1'b0;
    lsu_l1d.wready = 1'b1;
    tick(1);
    lsu_l1d.wready = 1'b0;
    tick(2);
    check(rou_lsu.sq_empty && !lsu_l1d.wvalid, "cancelled store survived the committed drain");

    fresh();
    pending_store();
    reset = 1'b1;
    check_pending();
    tick(2);
    reset = 1'b0;
    sq_forward_pending = 1'b0;
    exu_ioq_bcast.wen = 1'b0;
    exu_lsu.rvalid = 1'b0;
    exu_lsu.rvalid_b = 1'b0;
    tick(1);
    check(rou_lsu.sq_empty && !lsu_l1d.wvalid, "reset conflict hint created a store");
    $display("PASS: SQ unqualified forwarding hint cancellation XLEN=%0d", XLEN);
    $finish;
  end
endmodule

module tb_lsu_atomic_acquire;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = 4;
  `include "tb_lsu_harness.svh"
  task automatic fresh;
    reset = 1;
    init_lsu_inputs(1, 0, 0);
    tick(3);
    reset = 0;
    tick(1);
  endtask
  task automatic allocate(input bit aq, input bit writes);
    exu_ioq_bcast='0;
    exu_ioq_bcast.valid=1;
    exu_ioq_bcast.wen=writes;
    exu_ioq_bcast.dest=3;
    exu_ioq_bcast.tval=XLEN'('h80001000);
    exu_ioq_bcast.sq_waddr=XLEN'('h80001000);
    exu_ioq_bcast.sq_wdata=1;
    exu_ioq_bcast.alu=XLEN==64 ? 6'(`RAPT_SD_WSTRB) : 6'(`RAPT_SW_WSTRB);
    sq_acquire=aq;
    tick(1);
    exu_ioq_bcast.valid=0;
    exu_ioq_bcast.wen=0;
    sq_acquire=0;
  endtask
  task automatic reads(input bit blocked, input bit same_address, input bit distinct_offset = 0);
    exu_lsu.rvalid=1;
    exu_lsu.rvalid_b=1;
    exu_lsu.raddr=XLEN'(same_address?'h80001000:'h80002000);
    if (distinct_offset) exu_lsu.raddr += XLEN'(16);
    exu_lsu.raddr_b=exu_lsu.raddr;
    exu_lsu.ralu=`RAPT_ALU_LW__;
    exu_lsu.ralu_b=5'(`RAPT_ALU_LW__);
    lsu_l1d.rready=1;
    lsu_l1d.rready_b=1;
    #1;
    if (blocked) begin
      check(!lsu_l1d.rvalid && !exu_lsu.rready, "A read escaped resident acquire");
      check(!lsu_l1d.rvalid_b && !exu_lsu.rready_b, "B read/forward escaped resident acquire");
    end else begin
      check(exu_lsu.rready, "A read failed to resume");
      check(exu_lsu.rready_b, "B read failed to resume");
    end
    exu_lsu.rvalid=0;
    exu_lsu.rvalid_b=0;
  endtask
  task automatic scenario(input bit aq, input bit writes, input bit commits);
    fresh();
    allocate(aq, writes);
    reads(aq && writes, 0);
    reads(aq && writes, 1);
    rou_lsu.dest=3;
    rou_lsu.sq_vaddr=XLEN'('h80001000);
    rou_lsu.store=commits && writes;
    rou_lsu.valid=commits && writes;
    cmu_bcast.mem_context_invalidate=1;
    cmu_bcast.flush_pipe=1;
    tick(1);
    cmu_bcast.flush_pipe=0;
    cmu_bcast.mem_context_invalidate=0;
    rou_lsu.store=0;
    rou_lsu.valid=0;
    tick(2);
    if (commits && writes) begin
      check(lsu_l1d.wvalid && !rou_lsu.sq_empty, "commit plus flush lost store");
      repeat (5) begin
        // Flush invalidates the retained store's VA identity. Same-offset
        // queries must wait even for a relaxed store; a distinct offset
        // bypasses that alias hazard, but must still respect acquire.
        reads(1, 0);
        reads(1, 1);
        reads(aq, 0, 1);
        tick(1);
      end
      lsu_l1d.wready = 1;
      tick(1);
      lsu_l1d.wready = 0;
      tick(2);
    end
    check(rou_lsu.sq_empty, "flushed/drained/failed-SC entry left SQ resident");
    reads(0, 0);
    reads(0, 1);
    // Reuse the flushed/drained slot without reset: stale aq payload must
    // neither survive invalidation nor infect a newly allocated relaxed store.
    allocate(0, 1);
    reads(0, 0);
    reads(0, 1);
    $display("PASS CASE aq=%0d writes=%0d commits=%0d", aq, writes, commits);
  endtask
  task automatic branch_recovery(input int kind, input int context_event);
    fresh();
    allocate(0, 1);
    rou_lsu.dest=3;
    rou_lsu.sq_vaddr=XLEN'('h80001000);
    rou_lsu.store=1;
    rou_lsu.valid=1;
    tick(1);
    rou_lsu.store=0;
    rou_lsu.valid=0;
    cmu_bcast.ben=(kind==0);
    cmu_bcast.jen=(kind==1);
    cmu_bcast.jren=(kind==2);
    cmu_bcast.mem_context_invalidate=(context_event!=0);
    cmu_bcast.time_trap=(context_event==1);
    cmu_bcast.fence_time=(context_event==2);
    cmu_bcast.flush_pipe=1;
    tick(1);
    cmu_bcast.flush_pipe=0;
    cmu_bcast.time_trap=0;
    cmu_bcast.mem_context_invalidate=0;
    cmu_bcast.fence_time=0;
    cmu_bcast.ben=0;
    cmu_bcast.jen=0;
    cmu_bcast.jren=0;
    tick(2);
    check(lsu_l1d.wvalid && !rou_lsu.sq_empty, "branch recovery lost committed store");
    reads(context_event != 0, 0);
    reads(context_event != 0, 1);
    reads(0, 0, 1);
    lsu_l1d.wready = 1;
    tick(1);
    lsu_l1d.wready = 0;
    tick(2);
    check(rou_lsu.sq_empty, "branch recovery store failed to drain");
    reads(0, 0);
    reads(0, 1);
    $display("PASS BRANCH kind=%0d context_event=%0d", kind, context_event);
  endtask
  initial begin
    scenario(1, 1, 1);
    scenario(1, 1, 0);
    scenario(1, 0, 0);
    scenario(0, 1, 1);
    for (int kind = 0; kind < 3; kind++)
    for (int context_event = 0; context_event < 3; context_event++)
    branch_recovery(kind, context_event);
    $display("PASS: SQ acquire lifetime and both read paths XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_lsu_atomic_release ----
module tb_lsu_atomic_release;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = 4;
  `include "tb_lsu_harness.svh"
  task automatic scenario(input bit release_bit);
    reset = 1;
    init_lsu_inputs(1, 0, 0);
    tick(3);
    reset = 0;
    tick(1);
    // Older store has committed but its downstream completion is delayed.
    exu_ioq_bcast='0;
    exu_ioq_bcast.valid=1;
    exu_ioq_bcast.wen=1;
    exu_ioq_bcast.dest=3;
    exu_ioq_bcast.tval=XLEN'('h80001000);
    exu_ioq_bcast.sq_waddr=XLEN'('h80001000);
    exu_ioq_bcast.sq_wdata=1;
    exu_ioq_bcast.alu=6'(`RAPT_SW_WSTRB);
    tick(1);
    exu_ioq_bcast.valid=0;
    exu_ioq_bcast.wen=0;
    rou_lsu.dest=3;
    rou_lsu.sq_vaddr=XLEN'('h80001000);
    rou_lsu.store=1;
    rou_lsu.valid=1;
    tick(1);
    rou_lsu.store=0;
    rou_lsu.valid=0;
    tick(2);
    check(!rou_lsu.sq_empty && lsu_l1d.wvalid, "older store did not reach delayed drain");
    exu_lsu.rvalid=1;
    exu_lsu.raddr=XLEN'('h80002000);
    exu_lsu.ralu=`RAPT_ALU_LW__;
    exu_lsu.atomic_lock=1;
    exu_lsu.atomic_release=release_bit;
    lsu_l1d.rready=1;
    #1;
    $display("OBSERVE release=%0d older_write_pending=1 read_request=%0d read_complete=%0d",
             release_bit, lsu_l1d.rvalid, exu_lsu.rready);
    if (!release_bit) check(lsu_l1d.rvalid && exu_lsu.rready, "relaxed LR unnecessarily blocked");
    else begin
      repeat (5) begin
        check(!lsu_l1d.rvalid && !exu_lsu.rready,
              "release LR read escaped before older write completed");
        tick(1);
      end
      // Acknowledgement, not store allocation or architectural commit, opens
      // the read. All older writes have left SQ and the drain FSM is idle.
      lsu_l1d.wready = 1;
      tick(1);
      lsu_l1d.wready = 0;
      tick(2);
      check(rou_lsu.sq_empty, "older store failed to drain");
      check(lsu_l1d.rvalid && exu_lsu.rready, "release LR failed to resume after write completion");
    end
    exu_lsu.rvalid = 0;
  endtask
  initial begin
    scenario(0);
    scenario(1);
    $display("PASS: atomic release older-store drain XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_lsu_axi_io_order ----
module tb_lsu_axi_io_order;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = 4;
  // A write-back L2 owns bufferable cacheable stores. Without it, the
  // adapter must request a response from the final destination.
`ifdef RAPT_L2_STORE_WRITEBACK
  localparam logic [3:0] CacheableWrite = 4'b1111;
`else
  localparam logic [3:0] CacheableWrite = 4'b1110;
`endif
  `define TB_LSU_CACHE_EXTERNAL_BUS
  `include "tb_lsu_cache_harness.svh"

  // Actual SQ -> L1D -> bus -> AXI adapter. ROB commit and the external
  // device are modeled; no direct drive of any internal completion-ready.
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(4)
  ) axi ();
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(4)
  ) mem ();
  l1i_bus_if l1i_bus ();
  rapt_bus #(
      .XLEN(XLEN)
  ) bus_dut (
      .clock,
      .reset,
      .mem,
      .l1i_bus,
      .l1d_bus,
      .csr_bcast,
      .cmu_bcast,
      .coherent_ready(1'b1)
  );
  rapt_axi_master #(
      .XLEN(XLEN),
      .ID_W(4)
  ) adapter (
      .clock,
      .reset,
      .mem,
      .axi,
      .rd_req_cacheable(1'b0)
  );
  int aw_count, w_count, b_count, ar_count;
  always @(posedge clock) begin
    if (reset) begin
      aw_count=0;
      w_count=0;
      b_count=0;
      ar_count=0;
    end else begin
      if (axi.awvalid && axi.awready) aw_count++;
      if (axi.wvalid && axi.wready) w_count++;
      if (axi.bvalid && axi.bready) b_count++;
      if (axi.arvalid && axi.arready) ar_count++;
    end
  end
  task automatic init_external;
    axi.arready=0;
    axi.rid=0;
    axi.rlast=0;
    axi.rdata=0;
    axi.rresp=0;
    axi.rvalid=0;
    axi.awready=0;
    axi.wready=0;
    axi.bid=2;
    axi.bresp=0;
    axi.bvalid=0;
    l1i_bus.arvalid=0;
    l1i_bus.araddr=0;
    l1i_bus.arburst=0;
    l1i_bus.ar_ptw=0;
    l1i_bus.rpbmt=0;
    l1i_bus.noallocate = 0;
  endtask
  task automatic blocked;
    check(!exu_lsu.rready && !axi.arvalid && ar_count == 0,
          "younger IO read escaped before external write completion");
    check(!rou_lsu.sq_empty, "SQ emptied before external write completion");
  endtask
  task automatic warm_cache;
    bit completed;
    begin
      completed=0;
      exu_lsu.raddr=XLEN'('h80001000);
      exu_lsu.ralu=`RAPT_ALU_LW__;
      exu_lsu.rvalid=1;
      repeat (30) begin
        if (axi.arvalid) break;
        tick(1);
      end
      check(axi.arvalid && axi.arlen == 0, "warmup did not request single-word fill");
      axi.arready = 1;
      tick(1);
      axi.arready=0;
      axi.rid=2;
      axi.rvalid=1;
      axi.rdata=0;
      axi.rlast=1;
      #1;
      check(axi.rready && exu_lsu.rready, "warmup response not accepted");
      tick(1);
      axi.rvalid=0;
      exu_lsu.rvalid=0;
      tick(8);
      // Re-read through the real SQ/L1D path and require completion without AR.
      exu_lsu.rvalid = 1;
      repeat (12) begin
        #1;
        check(!axi.arvalid, "warmup reread missed cache");
        if (exu_lsu.rready) begin
          completed = 1;
          break;
        end
        tick(1);
      end
      check(completed, "warmup hit did not complete");
      tick(1);
      exu_lsu.rvalid = 0;
      tick(4);
      // The following store now exercises cache-hit byte merge, not only the
      // cold write-through path. Count external effects of the measured phase.
      aw_count=0;
      w_count=0;
      b_count=0;
      ar_count=0;
    end
  endtask
  task automatic scenario(input int region, input bit data_first, input bit flush_commit,
                          input logic [1:0] response);
    logic [XLEN-1:0] address;
    logic [3:0] expected_cache;
    begin
      reset = 1;
      init_inputs();
      init_external();
      tick(4);
      reset = 0;
      tick(2);
      if (region == 4) warm_cache();
      address=region==0 ? XLEN'('h10000000) : XLEN'('h80001000);
      expected_cache = region == 0 || region == 3 ? 0 : region == 1 || region == 4
          ? CacheableWrite : 2;
      exu_ioq_bcast='0;
      exu_ioq_bcast.valid=1;
      exu_ioq_bcast.wen=1;
      exu_ioq_bcast.dest=3;
      exu_ioq_bcast.tval=address;
      exu_ioq_bcast.sq_waddr=address;
      exu_ioq_bcast.sq_wdata=XLEN'('h12345678);
      exu_ioq_bcast.alu=6'(`RAPT_SW_WSTRB);
      sq_wpbmt[0]=region<2 || region==4 ? 0 : 2'(region-1);
      tick(1);
      exu_ioq_bcast.valid=0;
      exu_ioq_bcast.wen=0;
      rou_lsu.dest=3;
      rou_lsu.sq_vaddr=address;
      rou_lsu.store=1;
      rou_lsu.valid=1;
      cmu_bcast.flush_pipe=flush_commit;
      tick(1);
      cmu_bcast.flush_pipe=0;
      rou_lsu.store=0;
      rou_lsu.valid=0;
      exu_lsu.raddr=XLEN'('h10000004);
      exu_lsu.ralu=`RAPT_ALU_LW__;
      exu_lsu.rvalid=1;
      repeat (20) begin
        if (axi.awvalid && axi.wvalid) break;
        blocked();
        tick(1);
      end
      check(axi.awvalid && axi.wvalid, "write did not reach AXI");
      repeat (4) begin
        blocked();
        check(axi.awaddr == address && axi.awcache == expected_cache,
              "AXI write lost address or PMA/PBMT");
        check(axi.wdata == XLEN'('h12345678) && axi.wstrb == 4'hf && axi.wlast,
              "AXI write data/byte extent changed");
        tick(1);
      end
      if (data_first) axi.wready = 1;
      else axi.awready = 1;
      tick(1);
      axi.wready=0;
      axi.awready=0;
      repeat (4) begin
        blocked();
        tick(1);
      end
      if (data_first) axi.awready = 1;
      else axi.wready = 1;
      tick(1);
      axi.awready=0;
      axi.wready=0;
      repeat (7) begin
        blocked();
        check(!lsu_l1d.wready && !l1d_bus.wready, "internal write completed before B");
        tick(1);
      end
      check(aw_count == 1 && w_count == 1 && b_count == 0, "AW/W duplicated or B fabricated");
      // The device is allowed to delay making its write visible until B.
      // A status read must not be observed before this modeled visibility point.
      axi.bresp=response;
      axi.bvalid=1;
      #1;
      check(axi.bready, "adapter did not accept B");
      check(l1d_bus.wready && l1d_bus.werr == (response != 0), "B error lost before L1D");
      check(!lsu_l1d.wready, "B response bypassed the SQ acknowledgement register");
      check(mem.wr_rsp_error == (response != 0), "adapter lost B response error");
      tick(1);
      axi.bvalid = 0;
      #1;
      check(lsu_l1d.wready && lsu_l1d.werr == (response != 0), "registered B error lost before SQ");
      repeat (30) begin
        if (axi.arvalid) break;
        tick(1);
      end
      check(axi.arvalid && rou_lsu.sq_empty && b_count == 1,
            "IO read did not resume after B/drain");
      check(
          axi.araddr == XLEN'('h10000004) && axi.arlen == 0 && axi.arsize == 2 && axi.arcache == 0,
          "device read address/size/type incorrect");
      axi.arready = 1;
      tick(1);
      axi.arready=0;
      axi.rid=2;
      axi.rlast=1;
      axi.rvalid=1;
      axi.rdata=XLEN'(1) << (XLEN==64 ? 32 : 0);
      #1;
      check(axi.rready, "device response not accepted");
      check(exu_lsu.rready && !exu_lsu.trap && exu_lsu.rdata == 1, "IO read completion/data lost");
      tick(1);
      axi.rvalid=0;
      exu_lsu.rvalid=0;
      tick(4);
      check(aw_count == 1 && w_count == 1 && b_count == 1 && ar_count == 1,
            "external access repeated");
      if (region == 4 && response != 0) begin
        // A failed posted write may modify external bytes. A previously hot
        // line must be invalidated, then refetched rather than serving stale 0
        // or the intended but unconfirmed store value.
        exu_lsu.raddr=XLEN'('h80001000);
        exu_lsu.rvalid=1;
        repeat (30) begin
          #1;
          check(!exu_lsu.rready, "failed hot store left cached data visible");
          if (axi.arvalid) break;
          tick(1);
        end
        check(axi.arvalid && axi.araddr == XLEN'('h80001000), "failed hot store did not refetch");
        axi.arready = 1;
        tick(1);
        axi.arready=0;
        axi.rdata=XLEN'('h55);
        axi.rvalid=1;
        axi.rlast=1;
        #1;
        check(exu_lsu.rready && exu_lsu.rdata == XLEN'('h55),
              "post-error refill lost device value");
        tick(1);
        axi.rvalid=0;
        exu_lsu.rvalid=0;
        tick(4);
        check(ar_count == 2 && aw_count == 1 && w_count == 1 && b_count == 1,
              "post-error transaction duplicated");
      end
      $display("PASS IO AXI response=%0d region=%0d Wfirst=%0d flush=%0d XLEN=%0d", response,
               region, data_first, flush_commit, XLEN);
    end
  endtask
  // Device, NC and IO stores must hold younger IO reads until B under either
  // L1D policy. Regions 1 and 4 are cacheable PMEM: a write-back L1D owns
  // those stores (RVWMO needs a FENCE to order them before an IO read), so
  // their write-through B-ordering contract runs in the -wt variant.
  localparam bit WriteBack = `RAPT_L1D_WRITEBACK;
  initial begin
    for (int region = 0; region < 5; region++)
    if (!(WriteBack && (region == 1 || region == 4)))
      for (int first = 0; first < 2; first++)
      for (int flush = 0; flush < 2; flush++)
      for (int response = 0; response < 4; response++)
      if (response != 1) scenario(region, 1'(first), 1'(flush), 2'(response));
    $display("PASS: SQ/L1D/AXI external IO ordering XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_lsu_cbo_zero ----

module tb_lsu_cbo_zero;
  localparam int XLEN = 64;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  localparam logic [63:0] TestAddr = 64'h0000_0000_8000_103d;
  localparam logic [63:0] BlockBase = 64'h0000_0000_8000_1000;

  `include "tb_lsu_harness.svh"

  initial begin
    init_lsu_inputs(1'b1, '0, '0);
    tick(4);
    reset = 1'b0;
    tick(1);

    // Allocate one unaligned-address CBO.ZERO.  The architectural operation
    // selects the containing cache block, not merely the addressed dword.
    exu_ioq_bcast.valid = 1'b1;
    exu_ioq_bcast.wen = 1'b1;
    exu_ioq_bcast.alu = {1'b0, `RAPT_CBO_ZERO_WALU};
    exu_ioq_bcast.dest = 6'd9;
    exu_ioq_bcast.tval = TestAddr;
    exu_ioq_bcast.sq_waddr = TestAddr;
    exu_ioq_bcast.sq_wdata = 64'hdead_beef_cafe_f00d;
    tick(1);
    exu_ioq_bcast.valid = 1'b0;
    exu_ioq_bcast.wen = 1'b0;

    rou_lsu.valid = 1'b1;
    rou_lsu.store = 1'b1;
    rou_lsu.dest = 6'd9;
    rou_lsu.sq_vaddr = TestAddr;
    tick(1);
    rou_lsu.valid = 1'b0;
    rou_lsu.store = 1'b0;

    // Hold the final memory B while a committed ZERO survives a flush.
    lsu_l1d.wready = 1'b0;
    for (int cycle = 0; cycle < 20; cycle++) begin
      cmu_bcast.flush_pipe = cycle == 7;
      #1;
      check(lsu_l1d.wvalid && lsu_l1d.wzero, "CBO.ZERO lost its burst descriptor");
      check(lsu_l1d.waddr == BlockBase && lsu_l1d.wdata == 0,
            "CBO.ZERO descriptor did not retain its aligned block");
      check(!dut.sq_all_empty, "ZERO SQ entry freed before final B");
      tick(1);
    end
    cmu_bcast.flush_pipe = 0;
    lsu_l1d.wready = 1;
    tick(1);
    lsu_l1d.wready = 0;

    #1;
    check(!lsu_l1d.wvalid, "CBO.ZERO emitted more than one 64-byte block");
    tick(2);
    check(dut.sq_all_empty, "CBO.ZERO did not release its SQ entry");

    $display("PASS: Zicboz one 64-byte descriptor retained through delayed B and flush");
    $finish;
  end
endmodule

// ---- tb_lsu_hum_pmp ----
module tb_lsu_hum_pmp;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  localparam logic [XLEN-1:0] Addr = XLEN'(32'h80000080);
  `include "tb_lsu_harness.svh"

  task automatic setup(input bit forwarding);
    reset = 1;
    init_lsu_inputs(1, 32'h12345678, '0);
    tick(3);
    reset = 0;
    tick(2);
    if (forwarding) begin
      exu_ioq_bcast.valid=1;
      exu_ioq_bcast.wen=1;
      exu_ioq_bcast.alu=XLEN==64 ? `RAPT_SD_WSTRB : `RAPT_SW_WSTRB;
      exu_ioq_bcast.dest=7;
      exu_ioq_bcast.tval=Addr;
      exu_ioq_bcast.sq_waddr=Addr;
      exu_ioq_bcast.sq_wdata='h12345678;
      tick(1);
      exu_ioq_bcast.valid=0;
      exu_ioq_bcast.wen=0;
      tick(1);
    end
    // A locked minimum-size region has priority over a permissive background.
    init_pmp_state_defaults(1);
    pmp_state.pmp_raw_addr[0]=$bits(pmp_state.pmp_raw_addr[0])'(Addr>>2);
    pmp_state.pmp_mode_off[0]=0;
    pmp_state.pmp_mode_na4[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
    pmp_state.pmp_mode_napot[0] = `RAPT_PMP_GRANULARITY_LOG2 != 2;
    pmp_state.pmp_napot_mask[0] = (`RAPT_PADDR_BITS - 2)'(
        (1 << (`RAPT_PMP_GRANULARITY_LOG2 - 2)) - 1);
    pmp_state.pmp_cfg_l[0]=1;
    pmp_state.pmp_raw_addr[1]='1;
    pmp_state.pmp_napot_mask[1]='1;
    pmp_state.pmp_mode_off[1]=0;
    pmp_state.pmp_mode_napot[1]=1;
    pmp_state.pmp_cfg_r[1]=1;
    pmp_state.pmp_cfg_w[1]=1;
    exu_lsu.rvalid_b=1;
    exu_lsu.raddr_b=Addr;
    exu_lsu.ralu_b=`RAPT_ALU_LBU_;
    lsu_l1d.rdata_b='h12345678;
  endtask

  // Channel B decides PMP statically: only effective M mode with every entry
  // OFF completes there. Any other permitted load stays pending on B and is
  // retried through channel A, which performs the full registered PMP check.
  task automatic expect_b(input bit allowed, input bit forwarding);
    logic static_ok;
    static_ok = (csr_bcast.mprv ? csr_bcast.mpp : csr_bcast.priv) ==
    `RAPT_PRIV_M
    && (&pmp_state.pmp_mode_off);
    #1;
    lsu_l1d.rready_b = lsu_l1d.rvalid_b;
    #1;
    check(exu_lsu.rready_b == (allowed && static_ok),
          "HUM permission mismatch (forbidden completion or permitted load stalled)");
    check(lsu_l1d.rvalid_b == (allowed && static_ok && !forwarding),
          "HUM request escaped permission gate");
    if (allowed && static_ok) check(exu_lsu.rdata_b == 'h78, "allowed B load data incorrect");
  endtask

  initial begin
    for (int f = 0; f < 2; f++) begin
      setup(1'(f));
      expect_b(0, 1'(f));  // M mode is still subject to locked PMP.
      pmp_state.pmp_cfg_l[0] = 0;
      expect_b(1, 1'(f));
      csr_bcast.priv = `RAPT_PRIV_S;
      expect_b(0, 1'(f));
      csr_bcast.priv=`RAPT_PRIV_M;
      csr_bcast.mprv=1;
      csr_bcast.mpp=`RAPT_PRIV_U;
      expect_b(0, 1'(f));
      pmp_state.pmp_cfg_r[0] = 1;
      expect_b(1, 1'(f));
      pmp_state.pmp_cfg_r[0] = 0;
      // Denied B must stay pending, including while A is otherwise idle.
      repeat (3) begin
        expect_b(0, 1'(f));
        tick(1);
      end
    end
    setup(0);
    pmp_state.pmp_cfg_r[0] = 1;
    if (XLEN == 64 && `RAPT_PMP_GRANULARITY_LOG2 == 2) begin
      exu_lsu.ralu_b = `RAPT_ALU_LD__;
      expect_b(0, 0);  // Aligned eight-byte load partly matches a four-byte region.
      exu_lsu.ralu_b = `RAPT_ALU_LBU_;
      expect_b(1, 0);  // The byte at exactly the same address is permitted.
    end
    exu_lsu.raddr_b = `RAPT_PMP_GRANULARITY_LOG2 == 2 ? Addr + 3 : (Addr & ~XLEN'(4095)) + 4095;
    exu_lsu.ralu_b=`RAPT_ALU_LHU_;
    expect_b(0, 0);  // A two-byte access cannot partly match the protected region.
    exu_lsu.raddr_b='h0f001fff;
    exu_lsu.ralu_b=`RAPT_ALU_LHU_;
    expect_b(0, 0);  // SRAM endpoint: entire access must be mapped.
    for (int f = 0; f < 2; f++) begin
      setup(1'(f));
      init_pmp_state_defaults(1);  // All entries OFF: M mode completes on B.
      expect_b(1, 1'(f));
      csr_bcast.priv = `RAPT_PRIV_S;
      expect_b(0, 1'(f));  // S mode is never decided statically.
      csr_bcast.priv = `RAPT_PRIV_M;
    end
    $display("PASS: HUM cache and SQ-forward permissions, MPRV, PMP/PMA endpoints");
    $finish;
  end
  initial begin
    #20000;
    $fatal(1, "timeout");
  end
endmodule

// ---- tb_lsu_l1d_io_split ----
module tb_lsu_l1d_io_split;
  localparam int XLEN = `RAPT_XLEN;
  localparam int PteOffBits = $clog2(XLEN / 8);
  localparam int AttrCount = XLEN == 64 ? 3 : 1;
  localparam int LsuTbSqSize = 4;
  `include "tb_lsu_cache_harness.svh"
  logic [1:0] attr0, attr1;
  int delay_count, data_reads, io_reads;
  logic [1:0] visited_leaf;
  logic pending_ptw;
  logic [63:0] response_data;
  assign l1d_bus.rready = l1d_bus.arvalid && delay_count == 0;
  always_ff @(posedge clock) begin
    if (reset) begin
      delay_count <= 0;
      data_reads <= 0;
      io_reads <= 0;
      visited_leaf <= '0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        pending_ptw <= l1d_bus.ar_ptw;
        delay_count <= 3;
        if (l1d_bus.ar_ptw) begin
          if (l1d_bus.araddr[XLEN-1:12] == 'h80003) begin
            check(l1d_bus.araddr[11:PteOffBits+1] == 0, "walked an unexpected leaf PTE");
            visited_leaf[l1d_bus.araddr[PteOffBits]] <= 1;
          end
          case (l1d_bus.araddr[XLEN-1:12])
            'h80001: response_data <= ((XLEN == 64 ? 64'h80002000 : 64'h80003000) >> 2) | 1;
            'h80002: response_data <= ('h80003000 >> 2) | 1;
            'h80003:
            response_data <= ((l1d_bus.araddr[PteOffBits] ? 64'h82000000 : 64'h81000000) >> 2)
                        | 64'hcf | (64'(l1d_bus.araddr[PteOffBits] ? attr1 : attr0) << 61);
            default: response_data <= 0;
          endcase
        end else begin
          response_data <= 64'h5555555555555555;
          data_reads <= data_reads + 1;
          if (l1d_bus.rpbmt == 2) io_reads <= io_reads + 1;
        end
      end else if (delay_count > 0) begin
        delay_count <= delay_count - 1;
        if (delay_count == 1) begin
          l1d_bus.rdata <= response_data;
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
        end
      end
    end
  end
  task automatic check_user_replay;
    logic [XLEN-1:0] va;
    int reads_before;
    va = 'h40000020;
    reads_before = data_reads;
    csr_bcast.priv = `RAPT_PRIV_S;
    exu_ioq_bcast.valid = 1;
    exu_ioq_bcast.wen = 1;
    exu_ioq_bcast.alu = 6'(`RAPT_SW_WSTRB);
    exu_ioq_bcast.dest = 7;
    exu_ioq_bcast.tval = va;
    exu_ioq_bcast.sq_waddr = 'h81000020;
    exu_ioq_bcast.sq_wdata = 17;
    tick(1);
    exu_ioq_bcast.valid = 0;
    exu_ioq_bcast.wen = 0;
    cmu_bcast.mem_context_invalidate = 1;
    csr_bcast.priv = `RAPT_PRIV_U;
    tick(1);
    cmu_bcast.mem_context_invalidate = 0;
    exu_lsu.rvalid_b = 1;
    exu_lsu.raddr_b = va;
    exu_lsu.ralu_b = `RAPT_ALU_LW__;
    #1;
    check((|dut.sq_valid) && exu_lsu.rretry_b && !exu_lsu.rready_b && !lsu_l1d.rvalid_b,
          "younger U load failed to retry the resident S store");
    tick(1);
    exu_lsu.rvalid_b = 0;
    exu_lsu.raddr = va;
    exu_lsu.ralu = `RAPT_ALU_LW__;
    exu_lsu.rvalid = 1;
    #1;
    check(!exu_lsu.rready && !lsu_l1d.rvalid, "A bypassed the older S store");
    rou_lsu.store = 1;
    rou_lsu.valid = 1;
    rou_lsu.dest = 7;
    rou_lsu.sq_vaddr = va;
    tick(1);
    rou_lsu.valid = 0;
    rou_lsu.store = 0;
    cmu_bcast.rob_head = 8;
    for (int n = 0; n < 100 && !exu_lsu.rready; n++) tick(1);
    check(
        dut.sq_valid == 0 && exu_lsu.rready && exu_lsu.trap
          && exu_lsu.cause == `RAPT_CAUSE_LOAD_PAGE_FAULT && exu_lsu.tval == va,
        "A replay failed to report the user load page fault after store drain");
    check(data_reads == reads_before, "denied U access issued a data read");
    exu_lsu.rvalid = 0;
  endtask
  initial begin
    for (int a = 0; a < AttrCount; a++) begin
      for (int b = 0; b < AttrCount; b++) begin
        reset = 1;
        init_inputs();
        attr0 = 2'(a);
        attr1 = 2'(b);
        tick(4);
        reset = 0;
        pmp_update.addr_we = 1;
        pmp_update.raw_addr = '1;
        pmp_update.napot_mask = '1;
        pmp_update.cfg_we = 1;
        pmp_update.cfg_r = 1;
        pmp_update.cfg_w = 1;
        pmp_update.cfg_x = 1;
        pmp_update.mode_off[0] = 0;
        pmp_update.mode_napot = 1;
        tick(1);
        pmp_update.addr_we = 0;
        pmp_update.cfg_we = 0;
        csr_bcast.dmmu_en = 1;
        csr_bcast.menvcfg_pbmte = 1;
        csr_bcast.satp_ppn = 'h80001;
        // SQ pre-split PMP defaults are M-mode permissive; L1D walks use the
        // installed allow-all PMP and the real page tables above.
        csr_bcast.mprv = 0;
        tick(2);
        exu_lsu.raddr = 'h40000fff;
        exu_lsu.ralu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
        exu_lsu.rvalid = 1;
        for (int c = 0; c < 200; c++) begin
          #1;
          check(!l1d_bus.arvalid || l1d_bus.ar_ptw || l1d_bus.rpbmt != 2,
                "split load presented an IO data read");
          if (exu_lsu.rready) begin
            check(exu_lsu.trap == (a == 2 || b == 2), "mixed-page split fault missing");
            if (a == 2 || b == 2) begin
              check(exu_lsu.cause == 5, "mixed-page IO fault class wrong");
              check(exu_lsu.tval == (a == 2 ? 64'h40000fff : 64'h40001000),
                    "mixed-page IO fault VA wrong");
            end else check(exu_lsu.rdata == {XLEN / 8{8'h55}}, "split merge changed");
            check(io_reads == 0, "IO side effect escaped");
            check(data_reads == (a == 2 ? 0 : b == 2 ? 1 : 2), "wrong number of ordinary reads");
            check(visited_leaf == (a == 2 ? 2'b01 : 2'b11), "wrong split translation leaves");
            tick(1);
            exu_lsu.rvalid = 0;
            tick(4);
            break;
          end
          if (c == 199) fail("mixed-page IO split timeout");
          tick(1);
        end
        if (a == 0 && b == 0) check_user_replay();
      end
    end
    $display("PASS: SQ/L1D split across %0d page attribute pairs at XLEN=%0d", AttrCount ** 2,
             XLEN);
    $finish;
  end
endmodule

// ---- tb_lsu_lr_contract ----
// ---- tb_lsu_lr_sq_forward ----

module tb_lsu_lr_sq_forward;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  localparam logic [31:0] TestAddr = 32'h8000_0080;
  localparam int WordBytes = XLEN / 8;
  localparam logic [31:0] StoreData = 32'h89ab_cdef;

  `include "tb_lsu_harness.svh"

  task automatic allocate_store;
    begin
      exu_ioq_bcast.valid = 1'b1;
      exu_ioq_bcast.wen = 1'b1;
      exu_ioq_bcast.alu = 6'b00_1111;
      exu_ioq_bcast.dest = 6'd7;
      exu_ioq_bcast.tval = TestAddr;
      exu_ioq_bcast.sq_waddr = TestAddr;
      exu_ioq_bcast.sq_wdata = StoreData;
      tick(1);
      exu_ioq_bcast.valid = 1'b0;
      exu_ioq_bcast.wen = 1'b0;
      tick(1);
    end
  endtask

  task automatic drive_allocate(input logic [31:0] addr, input logic [31:0] data,
                                input logic [5:0] dest);
    begin
      exu_ioq_bcast.valid = 1'b1;
      exu_ioq_bcast.wen = 1'b1;
      exu_ioq_bcast.alu = 6'b00_1111;
      exu_ioq_bcast.dest = dest;
      exu_ioq_bcast.tval = addr;
      exu_ioq_bcast.sq_waddr = addr;
      exu_ioq_bcast.sq_wdata = data;
    end
  endtask

  task automatic drive_commit(input logic [31:0] addr, input logic [31:0] data,
                              input logic [5:0] dest);
    begin
      rou_lsu.store = 1'b1;
      rou_lsu.dest = dest;
      rou_lsu.sq_vaddr = addr;
      rou_lsu.valid = 1'b1;
    end
  endtask

  initial begin
    init_lsu_inputs(1'b1, 32'h1020_3040, '0);
    tick(5);
    reset = 1'b0;
    tick(2);

    allocate_store();

    exu_lsu.rvalid = 1'b1;
    exu_lsu.raddr = TestAddr;
    exu_lsu.ralu = `RAPT_ALU_LW__;
    exu_lsu.atomic_lock = 1'b0;
    #1;
    check(exu_lsu.rready, "ordinary load did not forward from full-width SQ store");
    check(exu_lsu.rdata == XLEN'(signed'(StoreData)), "ordinary SQ forwarding returned wrong data");
    check(!lsu_l1d.rvalid, "forwarded ordinary load unexpectedly reached L1D");

`ifdef RAPT_LSU_HUM
    exu_lsu.rvalid = 1'b0;
    csr_bcast.dmmu_en = 1'b1;
    exu_lsu.rvalid_b = 1'b1;
    exu_lsu.raddr_b = TestAddr;
    exu_lsu.ralu_b = `RAPT_ALU_LW__;
    #1;
    check(exu_lsu.rready_b && exu_lsu.rdata_b == XLEN'(signed'(StoreData)) && !lsu_l1d.rvalid_b,
          "same-context translated B load must forward from SQ");
    exu_lsu.raddr_b = TestAddr + 32'h1000;
    #1;
    check(exu_lsu.rretry_b && !exu_lsu.rready_b && !lsu_l1d.rvalid_b,
          "translated B 4K-alias load must retry an SQ conflict");
    exu_lsu.raddr_b = TestAddr;
    pmp_state.pmp_mode_off[0] = 1'b0;
    pmp_state.pmp_cfg_w[0] = 1'b1;
    pmp_state.pmp_cfg_r[0] = 1'b0;
    #1;
    check(exu_lsu.rretry_b && !exu_lsu.rready_b && !lsu_l1d.rvalid_b,
          "translated B load must retry when a write-only PMP region exists");
    pmp_state.pmp_mode_off[0] = 1'b1;
    pmp_state.pmp_cfg_w[0] = 1'b0;
    exu_lsu.rvalid = 1;
    #1;
    check(exu_lsu.rready && exu_lsu.rdata == XLEN'(signed'(StoreData)) && !lsu_l1d.rvalid,
          "same-context translated A load must forward from SQ");
    exu_lsu.rvalid = 0;
    exu_lsu.rvalid_b = 1'b0;
`endif

    exu_lsu.raddr = TestAddr + 32'h1000;
    #1;
    check(!exu_lsu.rready, "MMU alias load incorrectly forwarded from a different VA");
    check(!lsu_l1d.rvalid, "MMU alias load bypassed a pending SQ store");
    exu_lsu.raddr = TestAddr;
    csr_bcast.dmmu_en = 1'b0;

    exu_lsu.rvalid = 1'b1;
    exu_lsu.atomic_lock = 1'b1;
    #1;
    check(!exu_lsu.rready, "LR incorrectly completed through SQ forwarding");
    check(!lsu_l1d.rvalid, "LR reached L1D before the older store drained");
    tick(2);
    check(!exu_lsu.rready, "blocked LR became ready while SQ store remained pending");

    exu_lsu.rvalid = 1'b0;
    rou_lsu.store = 1'b1;
    rou_lsu.dest = 6'd7;
    rou_lsu.sq_vaddr = TestAddr;
    rou_lsu.valid = 1'b1;
    tick(1);
    rou_lsu.valid = 1'b0;
    rou_lsu.store = 1'b0;
    lsu_l1d.wready = 1'b1;
    tick(3);

    exu_lsu.rvalid = 1'b1;
    exu_lsu.atomic_lock = 1'b1;
    #1;
    check(lsu_l1d.rvalid, "LR did not reach L1D after the older store drained");
    check(lsu_l1d.atomic_lock, "LR request lost atomic_lock at the L1D boundary");
    lsu_l1d.rready = 1'b1;
    #1;
    check(exu_lsu.rready, "LR did not complete from L1D");
    check(exu_lsu.rdata == 32'h1020_3040, "LR returned wrong L1D data");

    exu_lsu.rvalid = 1'b0;
    lsu_l1d.rready = 1'b0;
    lsu_l1d.wready = 1'b0;
    reset = 1'b1;
    tick(2);
    reset = 1'b0;
    tick(1);

    drive_allocate(32'h8000_0100, 32'hc4aa_4680, 6'd10);
    tick(1);
    drive_allocate((32'h8000_0100 + WordBytes), 32'hc4bb_4680, 6'd11);
    tick(1);
    exu_ioq_bcast.valid = 1'b0;
    exu_ioq_bcast.wen = 1'b0;
    drive_commit(32'h8000_0100, 32'hc4aa_4680, 6'd10);
    tick(1);
    rou_lsu.valid = 1'b0;
    rou_lsu.store = 1'b0;

    lsu_l1d.wready = 1'b1;
    #1;
    check(lsu_l1d.wvalid, "first committed store was not presented");
    check(lsu_l1d.waddr == 32'h8000_0100, "first store address was corrupted");
    check(lsu_l1d.wdata == 32'hc4aa_4680, "first store lost bit 30");
    tick(1);

    drive_allocate((32'h8000_0100 + 2 * WordBytes), 32'hc4cc_4680, 6'd12);
    drive_commit((32'h8000_0100 + WordBytes), 32'hc4bb_4680, 6'd11);
    tick(1);
    exu_ioq_bcast.valid = 1'b0;
    exu_ioq_bcast.wen = 1'b0;
    rou_lsu.valid = 1'b0;
    rou_lsu.store = 1'b0;
    #1;
    check(lsu_l1d.wvalid, "second store disappeared after alloc+commit+drain");
    check(lsu_l1d.waddr == (32'h8000_0100 + WordBytes), "second store address was corrupted");
    check(lsu_l1d.wdata == 32'hc4bb_4680, "second store lost bit 30");
    tick(1);
    tick(1);

    drive_commit((32'h8000_0100 + 2 * WordBytes), 32'hc4cc_4680, 6'd12);
    tick(1);
    rou_lsu.valid = 1'b0;
    rou_lsu.store = 1'b0;
    #1;
    check(lsu_l1d.wvalid, "third store disappeared after concurrent allocation");
    check(lsu_l1d.waddr == (32'h8000_0100 + 2 * WordBytes), "third store address was corrupted");
    check(lsu_l1d.wdata == 32'hc4cc_4680, "third store lost bit 30");
    tick(2);
    check(dut.sq_all_empty, "SQ did not empty after lifecycle stress");

    reset = 1'b1;
    lsu_l1d.rready = 1'b0;
    tick(2);
    reset = 1'b0;
    tick(1);

    exu_lsu.rvalid = 1'b1;
    exu_lsu.atomic_lock = 1'b0; // ordinary split load, not the earlier LR
    exu_lsu.raddr = (32'h8000_0200 + WordBytes - 3);
    exu_lsu.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rready = 1'b1;
    lsu_l1d.rdata = XLEN'(32'h4433_2211) << (8 * (WordBytes - 4));
    #1;
    check(lsu_l1d.raddr == 32'h8000_0200, "misaligned low beat used wrong address");
    check(!exu_lsu.rready, "misaligned load completed before its high beat");
    tick(1);

    lsu_l1d.rdata = 32'h8877_6655;
    #1;
    check(lsu_l1d.raddr == (32'h8000_0200 + WordBytes), "misaligned high beat used wrong address");
    check(!exu_lsu.rready, "misaligned load completed on its high-beat cycle");
    tick(1);

    #1;
    check(exu_lsu.rready, "merged misaligned load did not complete");
    check(exu_lsu.rdata == 32'h5544_3322, "misaligned load merged the wrong bytes");
    tick(1);

    exu_lsu.raddr = 32'h8000_0300;
    lsu_l1d.rdata = 32'hdead_beef;
    #1;
    check(exu_lsu.rready, "no-bubble aligned follower did not complete");
    check(exu_lsu.rdata == XLEN'(32'shdead_beef),
          "aligned follower consumed stale misaligned merged data");

    $display("PASS: LSU forwarding and concurrent SQ lifecycle preserve store data");
    $finish;
  end
endmodule

// ---- tb_lsu_lr_alignment ----
module tb_lsu_lr_alignment;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  `include "tb_lsu_harness.svh"
  int cases = 0;
  initial begin
    for (int translated = 0; translated < 2; translated++)
    for (int bytes = 4; bytes <= XLEN / 8; bytes += 4)
    for (int offset = 1; offset < bytes; offset++) begin
      reset = 1;
      init_lsu_inputs(1, 0, 0);
      tick(3);
      reset = 0;
      tick(1);
      csr_bcast.dmmu_en=1'(translated);
      exu_lsu.raddr=XLEN'('h80001000)+XLEN'(offset);
      exu_lsu.ralu=bytes==4 ? `RAPT_ALU_LW__ : `RAPT_ALU_LD__;
      exu_lsu.atomic_lock=1;
      exu_lsu.rvalid=1;
      // L1D translates the original LR before checking physical alignment.
      repeat (2) begin
        #1;
        check(lsu_l1d.rvalid && lsu_l1d.atomic_lock && lsu_l1d.rmisaligned,
              "misaligned LR lost its alignment or atomic qualifier");
        check(lsu_l1d.raddr == exu_lsu.raddr && lsu_l1d.ralu == exu_lsu.ralu,
              "misaligned LR was split before translation");
        check(!exu_lsu.rready, "LR completed before the L1D decision");
        tick(1);
      end
      lsu_l1d.trap = 1;
      lsu_l1d.cause = translated ? `RAPT_CAUSE_LOAD_PAGE_FAULT : `RAPT_CAUSE_LOAD_ACC_FAULT;
      lsu_l1d.rready = 1;
      #1;
      check(exu_lsu.rready && exu_lsu.trap && exu_lsu.cause == lsu_l1d.cause,
            "misaligned LR lost the L1D fault");
      check(exu_lsu.tval == exu_lsu.raddr, "LR fault lost original VA");
      cases++;
    end
    $display("PASS: LR alignment before split XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_lsu_split_fault ----
module tb_lsu_split_fault;
  localparam int XLEN = `RAPT_XLEN;
  localparam int BeatBytes = XLEN / 8;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  `include "tb_lsu_harness.svh"
  task automatic run_fault(input int offset, input int fault_beat,
                           input logic [XLEN-1:0] fault_cause, input bit half = 0);
    logic [XLEN-1:0] va, expected;
    reset = 1;
    init_lsu_inputs(1, 0, 0);
    csr_bcast.dmmu_en = 1;
    tick(3);
    reset = 0;
    tick(1);
    va = 'h40000000 + XLEN'(offset);
    exu_lsu.raddr = va;
    exu_lsu.ralu = half ? `RAPT_ALU_LH__ : (XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__);
    exu_lsu.fp_rdata64_req = !half && XLEN == 32;
    exu_lsu.rvalid = 1;
    for (int beat = 0; beat <= fault_beat; beat++) begin
      #1;
      expected = (va & ~(XLEN'(BeatBytes) - XLEN'(1))) + XLEN'(beat) * XLEN'(BeatBytes);
      check(lsu_l1d.rvalid && lsu_l1d.raddr == expected, "split request address mismatch");
      if (half) check(lsu_l1d.rorig_size_m1 == 4'd1, "half split lost original two-byte width");
      check(lsu_l1d.rmisaligned == ((offset % (half ? 2 : 8)) != 0),
            "split request lost original alignment");
      lsu_l1d.rready = 0;
      tick(3);
      lsu_l1d.trap = beat == fault_beat;
      lsu_l1d.difftest_skip = 1;
      lsu_l1d.cause = fault_cause;
      lsu_l1d.rready = 1;
      tick(1);
      lsu_l1d.rready = 0;
      lsu_l1d.trap = 0;
    end
    lsu_l1d.cause = '1;
    #1;
    check(exu_lsu.rready && exu_lsu.trap && exu_lsu.cause == fault_cause,
          "split fault/cause did not persist until response");
    check(!exu_lsu.difftest_skip, "split fault incorrectly skipped reference");
    check(exu_lsu.tval == (fault_beat == 0 ? va : expected),
          "split fault VA was replaced or aligned down");
    tick(1);
    exu_lsu.rvalid = 0;
    tick(1);
  endtask
  task automatic run_success(input int skip_beat);
    reset = 1;
    init_lsu_inputs(1, 0, 0);
    tick(3);
    reset = 0;
    tick(1);
    exu_lsu.raddr=XLEN'('h80000001);
    exu_lsu.ralu=XLEN==64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    exu_lsu.fp_rdata64_req=XLEN==32;
    exu_lsu.rvalid=1;
    for (int beat = 0; beat < (XLEN == 32 ? 3 : 2); beat++) begin
      #1;
      check(lsu_l1d.rvalid, "split success request missing");
      lsu_l1d.difftest_skip=beat==skip_beat;
      lsu_l1d.rdata=0;
      lsu_l1d.rready=1;
      tick(1);
      lsu_l1d.rready = 0;
    end
    lsu_l1d.difftest_skip = 0;
    #1;
    check(exu_lsu.rready && !exu_lsu.trap, "split success response missing");
    check(exu_lsu.difftest_skip == (skip_beat >= 0),
          "split skip must reflect actual consumed beats");
    // A newly handed-off store makes the forwarding CAM conservative even
    // though this split load already consumed every beat. It must still return
    // its captured result, without issuing a new cache request or tripping the
    // blocked-unissued-load assertion (observed with RV32D nnet_test).
    exu_ioq_bcast.valid = 1;
    exu_ioq_bcast.wen = 1;
    exu_ioq_bcast.alu = 6'b00_1111;
    exu_ioq_bcast.tval = XLEN'('h80001000);
    exu_ioq_bcast.sq_waddr = XLEN'('h80001000);
    exu_ioq_bcast.sq_wdata = XLEN'('h12345678);
    #1;
    check(dut.load_in_sq && exu_lsu.rready && !lsu_l1d.rvalid,
          "store handoff blocked or reissued an already completed split load");
    tick(1);
    exu_ioq_bcast.valid = 0;
    exu_ioq_bcast.wen = 0;
    exu_lsu.rvalid = 0;
    tick(1);
  endtask
  initial begin
    for (int skip_beat = -1; skip_beat < (XLEN == 32 ? 3 : 2); skip_beat++) run_success(skip_beat);
    $display(
        "PASS: successful RAM split loads compare reference; per-beat device skip retained XLEN=%0d",
        XLEN);
    run_fault(4092, 0, `RAPT_CAUSE_LOAD_ACC_FAULT);
    if (XLEN == 32) run_fault(4088, 0, `RAPT_CAUSE_LOAD_ACC_FAULT);
    run_fault(4095, 0, `RAPT_CAUSE_LOAD_PAGE_FAULT);
    run_fault(4095, 1, `RAPT_CAUSE_LOAD_PAGE_FAULT);
    run_fault(4095, 1, `RAPT_CAUSE_LOAD_ACC_FAULT);
    if (XLEN == 32) run_fault(4089, 2, `RAPT_CAUSE_LOAD_PAGE_FAULT);
    for (int beat = 0; beat < 2; beat++) begin
      run_fault(4095, beat, `RAPT_CAUSE_LOAD_ACC_FAULT, 1);
      run_fault(4095, beat, `RAPT_CAUSE_LOAD_PAGE_FAULT, 1);
    end
    $display("PASS: half split first/second beat access/page faults XLEN=%0d SQ=%0d cases=4", XLEN,
             LsuTbSqSize);
    $display("PASS: split load fault address/cause retained for first, second and RV32 third beat");
    $finish;
  end
endmodule
