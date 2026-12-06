`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// ---- tb_lsu_atomic_contract ----
// ---- tb_lsu_atomic_acquire ----
`include "rapt.svh"
`include "rapt_if.svh"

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
`include "rapt.svh"
`include "rapt_if.svh"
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
`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
module tb_lsu_axi_io_order;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = 4;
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
      // AXI master deliberately clears AxCACHE[0] on writes.
      expected_cache=region==0 || region==3 ? 0 : region==1 || region==4 ? 14 : 2;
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
`include "rapt.svh"
`include "rapt_if.svh"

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
`include "rapt.svh"
`include "rapt_if.svh"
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
`include "rapt.svh"
`include "rapt_if.svh"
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

`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_lsu_lr_contract ----
// ---- tb_lsu_lr_sq_forward ----
`include "rapt.svh"
`include "rapt_if.svh"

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
`include "rapt.svh"
`include "rapt_if.svh"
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
`include "rapt.svh"
`include "rapt_if.svh"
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

// ---- tb_lsu_sq_random ----
`include "rapt.svh"
`include "rapt_if.svh"

module tb_lsu_sq_random;
  localparam int XLEN = `RAPT_XLEN;
  localparam int WordOffBits = $clog2(XLEN / 8);
  localparam int SQ_SIZE = 4;
  localparam int LsuTbSqSize = SQ_SIZE;
  localparam int CYCLES = 10000;

  `include "tb_lsu_harness.svh"

  logic model_valid[SQ_SIZE];
  logic model_committed[SQ_SIZE];
  logic [31:0] model_vaddr[SQ_SIZE];
  logic [31:0] model_paddr[SQ_SIZE];
  logic [31:0] model_data[SQ_SIZE];
  logic [4:0] model_alu[SQ_SIZE];
  logic [5:0] model_dest[SQ_SIZE];
  int context_epoch;
  int store_epoch[SQ_SIZE];
  int model_head;
  int model_cmt;
  int model_tail;
  int next_dest;
  bit previous_accepted, merged_follower;
  int cover_back_to_back = 0;

  int cover_pairs, cover_pair_wrap, cover_pair_flush;
  int cover_wrap;
  int cover_full;
  int cover_flush;
  int cover_concurrent;
  int cover_mmu_alias;
  int cover_mmu_bypass;
  int cover_exact_fwd;
  int cover_partial_block;
  int cover_bare_bypass;
  int drain_count;

  function automatic int next_index(input int index);
    return (index + 1) % SQ_SIZE;
  endfunction

  function automatic int valid_count;
    int count = 0;
    for (int index = 0; index < SQ_SIZE; index++) count += model_valid[index];
    return count;
  endfunction

  function automatic int youngest_match(input logic [31:0] addr);
    int result = -1;
    int index = model_head;
    for (int age = 0; age < SQ_SIZE; age++) begin
      if (model_valid[index] && model_vaddr[index][31:WordOffBits] == addr[31:WordOffBits])
        result = index;
      index = next_index(index);
    end
    return result;
  endfunction

  function automatic bit mmu_pageoff_conflict(input logic [31:0] addr);
    bit result = 1'b0;
    for (int index = 0; index < SQ_SIZE; index++) begin
      result |= model_valid[index] && (model_vaddr[index][11:WordOffBits] == addr[11:WordOffBits]);
    end
    result |= exu_ioq_bcast.valid && exu_ioq_bcast.wen && (exu_ioq_bcast.tval[11:WordOffBits] == addr[11:WordOffBits]);
    return result;
  endfunction

  task automatic clear_model;
    begin
      for (int index = 0; index < SQ_SIZE; index++) begin
        model_valid[index] = 1'b0;
        model_committed[index] = 1'b0;
        model_vaddr[index] = '0;
        model_paddr[index] = '0;
        model_data[index] = '0;
        model_alu[index] = '0;
        model_dest[index] = '0;
      end
      context_epoch = 0;
      for (int index = 0; index < SQ_SIZE; index++) store_epoch[index] = 0;
      model_head = 0;
      model_cmt = 0;
      model_tail = 0;
      next_dest = 1;
      previous_accepted = 1'b0;
      merged_follower = 0;
    end
  endtask

  task automatic check_store_output;
    int follower;
    bit pair_present;
    logic [4:0] mask;
    logic [31:0] data;
    follower = next_index(model_head);
    pair_present = model_valid[follower] && model_committed[follower]
        && model_paddr[follower] == model_paddr[model_head];
    if (!model_valid[model_head] || !model_committed[model_head]) begin
      check(!lsu_l1d.wvalid && !dut.skip_write_q, "SQ drained a speculative or invalid owner");
    end else if (dut.skip_write_q) begin
      // Release the younger half of an acknowledged merged write or an older
      // store completely covered by a committed successor at the same address.
      check(
          !lsu_l1d.wvalid && (merged_follower || (pair_present
            && (model_alu[model_head] & ~model_alu[follower]) == 0)),
          "invalid skipped SQ write");
    end else begin
      check(lsu_l1d.wvalid && !merged_follower, "committed SQ owner lost or repeated");
      check(lsu_l1d.waddr == model_paddr[model_head], "SQ drain address/order mismatch");
      mask = model_alu[model_head];
      data = model_data[model_head];
      if (dut.merged_write_q) begin
        check(pair_present, "merged write lacks a committed same-word successor");
        mask |= model_alu[follower];
        for (int byte_lane = 0; byte_lane < 4; byte_lane++) begin
          if (model_alu[follower][byte_lane])
            data[8*byte_lane+:8] = model_data[follower][8*byte_lane+:8];
        end
      end
      check(lsu_l1d.walu == 8'(mask) && !lsu_l1d.wzero, "SQ drain width mismatch");
      for (int byte_lane = 0; byte_lane < 4; byte_lane++) begin
        if (mask[byte_lane])
          check(lsu_l1d.wdata[8*byte_lane+:8] == data[8*byte_lane+:8], "SQ drain data mismatch");
      end
    end
    merged_follower = lsu_l1d.wvalid && lsu_l1d.wready && dut.merged_write_q;
  endtask

  task automatic drive_load_probe(input int kind);
    int match;
    int candidate;
    bit allocation_conflict;
    logic [31:0] probe_addr;
    begin
      exu_lsu.rvalid = 1'b1;
      exu_lsu.atomic_lock = 1'b0;
      exu_lsu.ralu = `RAPT_ALU_LW__;
      probe_addr = 32'h8100_0000 | (($urandom & 32'h000003ff) << WordOffBits);
      match = -1;

      if ((kind == 0 || kind == 1 || kind == 2 || kind == 3) && valid_count() != 0) begin
        candidate = model_head;
        for (int age = 0; age < SQ_SIZE; age++) begin
          if (model_valid[candidate]
              && ((kind == 0 && model_alu[candidate] == `RAPT_SW_WSTRB)
                  || (kind == 1 && model_alu[candidate] != `RAPT_SW_WSTRB)
                  || kind == 2 || kind == 3))
            probe_addr = model_vaddr[candidate] + ((kind == 2) ? 32'h0040_0000 : 32'h0);
          candidate = next_index(candidate);
        end
        match = youngest_match(probe_addr);
      end else begin
        for (int attempt = 0; attempt < SQ_SIZE + 1; attempt++) begin
          if ((kind == 4) ? !mmu_pageoff_conflict(probe_addr) : (youngest_match(probe_addr) < 0))
            break;
          probe_addr += XLEN / 8;
        end
      end

      csr_bcast.dmmu_en = (kind == 2 || kind == 4);
      exu_lsu.atomic_lock = (kind == 3);
      exu_lsu.raddr = probe_addr;
      #1;

      // Track address identity by recovery epoch, independently of DUT flags.
      // Search youngest first: an unresolved younger alias masks older data.
      match = -1;
      for (int age = SQ_SIZE - 1; age >= 0; age--) begin
        candidate = (model_head + age) % SQ_SIZE;
        if (model_valid[candidate] &&
            ((csr_bcast.dmmu_en || store_epoch[candidate] != context_epoch)
             ? model_vaddr[candidate][11:WordOffBits] == probe_addr[11:WordOffBits]
             : model_vaddr[candidate][31:WordOffBits] == probe_addr[31:WordOffBits])) begin
          match = candidate;
          break;
        end
      end
      // Aligned stores in this model cover one word. The shared handoff hint
      // checks the page-offset word indices of active query ports.
      allocation_conflict = exu_ioq_bcast.valid && exu_ioq_bcast.wen
          && (exu_ioq_bcast.tval[11:WordOffBits] == probe_addr[11:WordOffBits]
              || (exu_lsu.rvalid_b && exu_ioq_bcast.tval[11:WordOffBits] == exu_lsu.raddr_b[11:WordOffBits]));
      if (allocation_conflict || (match >= 0 &&
          (store_epoch[match] != context_epoch || model_vaddr[match][31:WordOffBits] != probe_addr[31:WordOffBits]))) begin
        check(!exu_lsu.rready && !lsu_l1d.rvalid, "unresolved address identity bypassed SQ");
        cover_mmu_alias++;
      end else if ((kind == 2 || kind == 4) && mmu_pageoff_conflict(probe_addr)) begin
        check(!exu_lsu.rready && !lsu_l1d.rvalid,
              "DMMU load bypassed a possible physical alias in SQ");
        cover_mmu_alias++;
      end else if (kind == 2 || kind == 4) begin
        check(lsu_l1d.rvalid, "DMMU load with a disjoint page offset was unnecessarily blocked");
        cover_mmu_bypass++;
      end else if (kind == 3 && match >= 0) begin
        check(!exu_lsu.rready && !lsu_l1d.rvalid, "LR bypassed a matching pending SQ store");
      end else if (match >= 0 && model_alu[match] == `RAPT_SW_WSTRB) begin
        check(exu_lsu.rready, "youngest full-width SQ match did not forward");
        check(exu_lsu.rdata == XLEN'(signed'(model_data[match])),
              "youngest SQ forwarding data mismatch");
        check(!lsu_l1d.rvalid, "forwarded load reached L1D");
        cover_exact_fwd++;
      end else if (match >= 0) begin
        check(!exu_lsu.rready && !lsu_l1d.rvalid, "partial matching store did not block load");
        cover_partial_block++;
      end else begin
        check(lsu_l1d.rvalid, $sformatf(
              {
                "unrelated bare load blocked kind=%0d addr=%08x model=%0d ",
                "dut_valid=%b load_in_sq=%b mmio=%b store_state=%0d"
              },
              kind,
              probe_addr,
              valid_count(),
              dut.sq_valid,
              dut.load_in_sq,
              dut.mmio_load_blocked,
              dut.state_store
              ));
        cover_bare_bypass++;
      end
    end
  endtask

  initial begin
    automatic int seed = 32'h51ab_2026;
    int requested_seed;
    int random_discard;
    bit do_alloc;
    bit do_commit, do_pair;
    bit do_flush;
    bit accepted_store;
    int old_tail;
    int old_cmt;
    int old_head;
    logic [31:0] alloc_base;
    logic [31:0] alloc_data;
    logic [4:0] alloc_width;

    if ($value$plusargs("SEED=%d", requested_seed)) seed = requested_seed;
    random_discard = $urandom(seed);
    init_lsu_inputs(1'b0, 32'h5a5a_a5a5, `RAPT_ALU_LW__);
    clear_model();
    tick(5);
    reset = 1'b0;
    tick(2);

    // A store leaves the IOQ and allocates its SQ entry on this edge. The
    // younger MMU load must not slip into L1D during the one-cycle ownership
    // handoff before sq_valid reflects the new entry.
    @(negedge clock);
    csr_bcast.dmmu_en = 1'b1;
    exu_ioq_bcast.valid = 1'b1;
    exu_ioq_bcast.wen = 1'b1;
    exu_ioq_bcast.alu = `RAPT_SB_WSTRB;
    exu_ioq_bcast.dest = $bits(exu_ioq_bcast.dest)'(next_dest);
    exu_ioq_bcast.tval = 32'h4000_0008;
    exu_ioq_bcast.sq_waddr = 32'h8000_2008;
    exu_ioq_bcast.sq_wdata = 32'h0000_0082;
    exu_lsu.rvalid = 1'b1;
    exu_lsu.raddr = 32'h4040_0008;
    exu_lsu.ralu = `RAPT_ALU_LBU_;
    #1;
    check(!lsu_l1d.rvalid, "DMMU load entered L1D during same-cycle SQ allocation handoff");
    exu_lsu.raddr = (32'h4040_0008 + XLEN / 8);
    #1;
    check(lsu_l1d.rvalid, "disjoint translated load stalled during SQ handoff");
    reset = 1'b1;
    tick(1);
    init_lsu_inputs(1'b0, 32'h5a5a_a5a5, `RAPT_ALU_LW__);
    reset = 1'b0;
    tick(2);

    for (int cycle = 0; cycle < CYCLES; cycle++) begin
      @(negedge clock);
      exu_ioq_bcast.valid = 1'b0;
      exu_ioq_bcast.wen = 1'b0;
      rou_lsu.valid = 1'b0;
      rou_lsu.store = 1'b0;
      rou_lsu.second_store = 1'b0;
      cmu_bcast.flush_pipe = 1'b0;
      cmu_bcast.mem_context_invalidate = 1'b0;
      csr_bcast.dmmu_en = 1'b0;
      exu_lsu.rvalid = 1'b0;
      exu_lsu.atomic_lock = 1'b0;
      lsu_l1d.wready = ($urandom_range(0, 3) != 0);

      check_store_output();
      accepted_store = dut.skip_write_q || (lsu_l1d.wvalid && lsu_l1d.wready);

      do_flush = ($urandom_range(0, 63) == 0);
      do_alloc = !do_flush && !model_valid[model_tail] && ($urandom_range(0, 2) != 0);
      do_commit = model_valid[model_cmt] && !model_committed[model_cmt]
                  && ($urandom_range(0, 2) != 0);

      do_pair = do_commit && model_valid[next_index(model_cmt)]
          && !model_committed[next_index(model_cmt)] && ($urandom_range(0, 1) == 1);

      if (do_alloc) begin
        alloc_base = 32'h8000_0000 | (($urandom & 32'h00000fff) << WordOffBits);
        alloc_data = ($urandom | 32'h4000_0000);
        case ($urandom_range(
            0, 3
        ))
          0: alloc_width = `RAPT_SB_WSTRB;
          1: alloc_width = `RAPT_SH_WSTRB;
          default: alloc_width = `RAPT_SW_WSTRB;
        endcase
        exu_ioq_bcast.valid = 1'b1;
        exu_ioq_bcast.wen = 1'b1;
        exu_ioq_bcast.alu = {1'b0, alloc_width};
        exu_ioq_bcast.dest = $bits(exu_ioq_bcast.dest)'(next_dest);
        exu_ioq_bcast.tval = alloc_base;
        exu_ioq_bcast.sq_waddr = alloc_base ^ 32'h0040_0000;
        exu_ioq_bcast.sq_wdata = alloc_data;
      end

      if (do_commit) begin
        rou_lsu.valid = 1'b1;
        rou_lsu.store = 1'b1;
        rou_lsu.dest = model_dest[model_cmt];
        rou_lsu.sq_vaddr = model_vaddr[model_cmt];
      end

      if (do_pair) begin
        rou_lsu.second_store = 1;
        rou_lsu.second_dest = model_dest[next_index(model_cmt)];
        rou_lsu.second_sq_vaddr = model_vaddr[next_index(model_cmt)];
        cover_pairs++;
        if (next_index(model_cmt) == 0) cover_pair_wrap++;
        if (do_flush) cover_pair_flush++;
      end

      // The epoch model below represents a translation-context flush.
      cmu_bcast.mem_context_invalidate = do_flush;
      if (do_flush) begin
        cmu_bcast.flush_pipe = 1'b1;
        cmu_bcast.mem_context_invalidate = 1'b1;
        cover_flush++;
      end

      if ((cycle & 3) == 0) drive_load_probe($urandom_range(0, 4));
      else #1;

      if (do_alloc && do_commit && accepted_store) cover_concurrent++;
      if (valid_count() == SQ_SIZE) cover_full++;

      old_tail = model_tail;
      old_cmt = model_cmt;
      old_head = model_head;
      @(posedge clock);
      #1;

      if (do_commit) begin
        model_committed[old_cmt] = 1;
        model_cmt = next_index(old_cmt);
        if (do_pair) begin
          model_committed[model_cmt] = 1;
          model_cmt = next_index(model_cmt);
        end
      end
      if (do_flush) begin
        context_epoch++;
        for (int index = 0; index < SQ_SIZE; index++) begin
          if (model_valid[index] && !model_committed[index]) model_valid[index] = 1'b0;
        end
        model_tail = model_cmt;
      end else begin
        if (do_alloc) begin
          store_epoch[old_tail] = context_epoch;
          model_valid[old_tail] = 1'b1;
          model_committed[old_tail] = 1'b0;
          model_vaddr[old_tail] = exu_ioq_bcast.tval;
          model_paddr[old_tail] = exu_ioq_bcast.sq_waddr;
          model_data[old_tail] = exu_ioq_bcast.sq_wdata;
          model_alu[old_tail] = exu_ioq_bcast.alu[4:0];
          model_dest[old_tail] = exu_ioq_bcast.dest;
          model_tail = next_index(old_tail);
          next_dest++;
          if (model_tail == 0) cover_wrap++;
        end
      end

      if (accepted_store) begin
        model_valid[old_head] = 1'b0;
        model_committed[old_head] = 1'b0;
        model_head = next_index(old_head);
        drain_count++;
      end
      if (previous_accepted && accepted_store) cover_back_to_back++;
      previous_accepted = accepted_store;
    end

    exu_lsu.rvalid = 1'b0;
    csr_bcast.dmmu_en = 1'b0;
    cmu_bcast.flush_pipe = 1'b0;
    cmu_bcast.mem_context_invalidate = 1'b0;
    while (valid_count() != 0) begin
      @(negedge clock);
      exu_ioq_bcast.valid = 1'b0;
      exu_ioq_bcast.wen = 1'b0;
      rou_lsu.valid = 1'b0;
      rou_lsu.store = 1'b0;
      rou_lsu.second_store = 1'b0;
      lsu_l1d.wready = 1'b1;
      check_store_output();
      accepted_store = dut.skip_write_q || lsu_l1d.wvalid;
      do_commit = model_valid[model_cmt] && !model_committed[model_cmt];
      old_cmt = model_cmt;
      old_head = model_head;
      if (do_commit) begin
        rou_lsu.valid = 1'b1;
        rou_lsu.store = 1'b1;
        rou_lsu.dest = model_dest[model_cmt];
        rou_lsu.sq_vaddr = model_vaddr[model_cmt];
      end
      @(posedge clock);
      #1;
      if (do_commit) begin
        model_committed[old_cmt] = 1'b1;
        model_cmt = next_index(old_cmt);
      end
      if (accepted_store) begin
        model_valid[old_head] = 1'b0;
        model_committed[old_head] = 1'b0;
        model_head = next_index(old_head);
        drain_count++;
      end
      if (previous_accepted && accepted_store) cover_back_to_back++;
      previous_accepted = accepted_store;
    end

    check(cover_pairs > 0 && cover_pair_wrap > 0 && cover_pair_flush > 0,
          "missing dual store mark, wrap or flush coverage");
    $display("SQ mark pairs=%0d wrap=%0d flush=%0d", cover_pairs, cover_pair_wrap,
             cover_pair_flush);
    check(cover_back_to_back > 0, "no back-to-back store responses exercised");
    check(cover_wrap > 20, "insufficient SQ wrap coverage");
    check(cover_full > 0, "SQ full state was not covered");
    check(cover_flush > 20, "insufficient flush coverage");
    check(cover_concurrent > 0, "alloc+commit+drain concurrency was not covered");
    check(cover_mmu_alias > 20, "insufficient MMU alias coverage");
    check(cover_mmu_bypass > 20, "insufficient MMU page-offset bypass coverage");
    check(cover_exact_fwd > 20, "insufficient exact forwarding coverage");
    check(cover_partial_block > 10, "insufficient partial-store coverage");
    check(cover_bare_bypass > 20, "insufficient bare bypass coverage");
    check(drain_count > 100, "insufficient store drain coverage");

    $display(
        "PASS: randomized LSU SQ scoreboard seed=%0d wraps=%0d flush=%0d concurrent=%0d alias=%0d mmu_bypass=%0d fwd=%0d partial=%0d drains=%0d",
        seed, cover_wrap, cover_flush, cover_concurrent, cover_mmu_alias, cover_mmu_bypass,
        cover_exact_fwd, cover_partial_block, drain_count);
    $finish;
  end
endmodule

`include "rapt.svh"
`include "rapt_if.svh"

`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_lsu_killed_consumer ----
`include "rapt.svh"
`include "rapt_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// Actual IOQ/SQ/L1D completion into two local-wake IQs. A killed refill
// retains its bus ID while a new generation reuses the physical destination.
module tb_lsu_killed_consumer;
  import rapt_pkg::*;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Words = `RAPT_CACHE_LINE_BYTES / (XLEN / 8);
  localparam logic [XLEN-1:0] OldAddr = XLEN'('h80000000);
  localparam logic [XLEN-1:0] NewAddr = XLEN'('h80001000);
  localparam logic [XLEN-1:0] NewValue = XLEN'('h12345678);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  l1d_bus_if l1d_bus ();
  rou_lsu_if rou_lsu ();
  dpu_ioq_if disp_ioq ();
  dispatch_slot_t dispatch[DispatchWidth], consumer_dispatch[DispatchWidth];
  completion_t completion[CompletionPorts], exu_ioq_bcast;
  completion_t local_fp_wake[CompletionPorts];
  logic pmu_sq_full;
  assign local_fp_wake = '{default: '0};
  for (genvar p = 0; p < CompletionPorts; p++) begin : g_completion
    assign completion[p] = p == completion_memory_port(CoreConfig) ? exu_ioq_bcast : '0;
  end
  `include "tb_lsu_integer_reads.svh"
rapt_lsu #(
      .LateOperands(1'b1)
  ) dut (
      .int_source_regs(test_int_sources),
      .operand_read_address(test_operand_address),
      .operand_read_value(test_operand_value),
      .operand_read_valid(test_operand_valid),
      .wb_accept(1'b1),
      .cancel_pending(1'b0),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .lsu_younger_busy(),
      .*
  );
  rapt_l1d #(
      .WriteBack(1),
      .L1D_LEN(2),
      .L1D_SIZE(4),
      .L1D_N_WAYS(1)
  ) cache (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_idle(),
      .writeback_error(),
      .writeback_drain(1'b0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .exu_l1d,
      .l1d_bus,
      .coherent_addr('0),






      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0)
  );
  logic consumer_alloc = 0, consumer_enable = 0;
  logic [1:0] consumer_ready;
  for (genvar q = 0; q < 2; q++) begin : g_consumer
    dpu_iq_if #(.RS_SIZE(4)) disp ();
    issue_packet_t issue[1];
    for (genvar s = 0; s < DispatchWidth; s++) begin : g_dispatch
      assign disp.accept[s] = s == 0 && consumer_alloc;
      assign disp.rs_idx[s] = disp.free_idx[s];
    end
    rapt_iq #(
        .IQ_SIZE(4),
        .NumIssuePorts(1),
        .ComboCdbWake(1'b1)
    ) iq (
        .cancel_valid(1'b0),
        .cancel_head('0),
        .cancel_owner('0),
        .clock,
        .reset,
        .dispatch(consumer_dispatch),
        .completion,
        .disp,
        .cmu_bcast,
        .combo_source(completion),
        .issue_enable(consumer_enable),
        .issue,
        .occ_o(),
        .pmu_iq_full(),
        .local_operand_wake('{default: '0}),
        .resource_ready('1)
    );
    assign consumer_ready[q] = issue[0].valid;
    always @(posedge clock)
      if (!reset && issue[0].valid) begin
        if (issue[0].op1 != NewValue || issue[0].op2 != XLEN'(7)
          || issue[0].dest != 5 || issue[0].generation != 2)
          $fatal(1, "consumer %0d captured a killed value or changed owner", q);
      end
  end
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  logic [3:0] pending = 0;
  logic [XLEN-1:0] request_addr[4];
  int requests = 0, results = 0;
  bit allow_result = 0;
  assign l1d_bus.rready = !reset;
  assign l1d_bus.idle = pending == 0;
  assign l1d_bus.rerr = 0;
  assign l1d_bus.ptw_rerr = 0;
  assign l1d_bus.ptw_rvalid = 0;
  assign l1d_bus.wready = 0;
  assign l1d_bus.werr = 0;
  assign l1d_bus.posted_busy = 0;
  assign l1d_bus.posted_error = 0;
  assign l1d_bus.posted_error_addr = 0;
  assign l1d_bus.difftest_skip = 0;
  always @(posedge clock)
    if (!reset) begin
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        check(l1d_bus.ar_mshr && !l1d_bus.ar_ptw, "expected a tagged cache refill");
        check(!pending[l1d_bus.ar_mshr_id], "MSHR ID reused before killed RLAST");
        pending[l1d_bus.ar_mshr_id] = 1;
        request_addr[l1d_bus.ar_mshr_id] = l1d_bus.araddr;
        requests++;
      end
      if (l1d_bus.rvalid && l1d_bus.rlast) pending[l1d_bus.r_mshr_id] = 0;
      if (exu_ioq_bcast.valid) begin
        check(allow_result, "killed refill woke a reused physical destination");
        check(
            !exu_ioq_bcast.trap && exu_ioq_bcast.dest == 4
          && exu_ioq_bcast.generation == 2 && exu_ioq_bcast.result == NewValue,
            "new load completion lost generation or value");
        results++;
      end
    end
  task automatic enqueue(input logic [XLEN-1:0] a, input int owner, generation);
    @(negedge clock);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    dispatch[0].op1 = a;
    dispatch[0].prd = 7;
    dispatch[0].dest = $bits(dispatch[0].dest)'(owner);
    dispatch[0].generation = $bits(dispatch[0].generation)'(generation);
    dispatch[0].uop.rd = 7;
    disp_ioq.accept[0] = 1;
    @(negedge clock);
    disp_ioq.accept[0] = 0;
    dispatch[0] = '0;
  endtask
  task automatic refill(input int id, input logic [XLEN-1:0] value);
    for (int w = 0; w < Words; w++) begin
      @(negedge clock);
      l1d_bus.rvalid = 1;
      l1d_bus.r_mshr = 1;
      l1d_bus.r_mshr_id = 2'(id);
      l1d_bus.rdata = value;
      l1d_bus.rlast = w == Words-1;
      @(negedge clock);
      l1d_bus.rvalid = 0;
    end
  endtask

  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b0);
    dispatch = '{default: '0};
    consumer_dispatch = '{default: '0};
    disp_ioq.accept = '{default: 0};
    rou_lsu.store = 0;
    rou_lsu.valid = 0;
    rou_lsu.dest = 0;
    rou_lsu.sq_vaddr = 0;
    rou_lsu.pc = 0;
    rou_lsu.second_store = '0;
    rou_lsu.second_dest = '0;
    rou_lsu.second_sq_vaddr = '0;
    pmp_update.addr_we = 0;
    pmp_update.addr_idx = 0;
    pmp_update.raw_addr = 0;
    pmp_update.napot_mask = 0;
    pmp_update.cfg_we = 0;
    pmp_update.cfg_r = 0;
    pmp_update.cfg_w = 0;
    pmp_update.cfg_x = 0;
    pmp_update.cfg_l = 0;
    pmp_update.mode_off = '1;
    pmp_update.mode_tor = 0;
    pmp_update.mode_na4 = 0;
    pmp_update.mode_napot = 0;
    l1d_bus.rvalid = 0;
    l1d_bus.r_mshr = 1;
    l1d_bus.r_mshr_id = 0;
    l1d_bus.rdata = 0;
    l1d_bus.rlast = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    cmu_bcast.rob_head = 3;
    enqueue(OldAddr, 3, 1);
    for (int n = 0; n < 100 && requests != 1; n++) @(negedge clock);
    check(pending[0] && request_addr[0] == OldAddr, "old miss was not allocated");
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.flush_pipe = 0;
    cmu_bcast.rob_head = 4;
    enqueue(NewAddr, 4, 2);
    consumer_dispatch[0].uop.schedule.issue_ports = 1;
    consumer_dispatch[0].pr1 = 7;
    consumer_dispatch[0].op2 = 7;
    consumer_dispatch[0].dest = 5;
    consumer_dispatch[0].generation = 2;
    consumer_alloc = 1;
    @(negedge clock);
    consumer_alloc = 0;
    consumer_enable = 1;
    for (int n = 0; n < 100 && requests != 2; n++) @(negedge clock);
    check(pending[1] && request_addr[1] == NewAddr, "new miss did not retain a separate ID");
    refill(0, XLEN'('hdeadbeef));
    repeat (5) @(negedge clock);
    check(results == 0 && consumer_ready == 0, "late killed data escaped into local wakeup");
    consumer_enable = 0;
    allow_result = 1;
    refill(1, NewValue);
    for (int n = 0; n < 100 && results == 0; n++) @(negedge clock);
    check(results == 1, "new generation did not complete exactly once");
    repeat (3) @(negedge clock);
    consumer_enable = 1;
    #1;
    check(consumer_ready == 2'b11, "ALQ/BRQ-style operands failed to retain the new result");
    @(negedge clock);
    consumer_enable = 0;
    repeat (10) @(negedge clock);
    check(results == 1 && pending == 0, "refill or completion owner leaked");
    $display("PASS: B1 killed MSHR cannot wake reused ALQ/BRQ consumers RV%0d", XLEN);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "B1 killed-consumer timeout");
  end
endmodule

// ---- tb_lsu_request_boundary ----
`include "rapt.svh"
`include "rapt_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// Back-to-back IOQ requests through the real SQ, cache and DPTW, including
// the B-to-A fallback for a split access and ordered device reads.
module tb_lsu_request_boundary;
  import rapt_pkg::*;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  l1d_bus_if l1d_bus ();
  rou_lsu_if rou_lsu ();
  dpu_ioq_if disp_ioq ();
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t completion[CompletionPorts], exu_ioq_bcast;
  completion_t local_fp_wake[CompletionPorts];
  logic pmu_sq_full;
  l2tlb_req_t tlb_req[2];
  l2tlb_rsp_t tlb_rsp[2];
  logic [1:0] tlb_ready;
  assign tlb_req[0] = '0;
  rapt_l2tlb #(
      .Entries(4)
  ) shared_tlb (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .flush(cmu_bcast.fence_time),
      .req_i(tlb_req),
      .ready_o(tlb_ready),
      .rsp_o(tlb_rsp),
      .cancel(1'b0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1)
  );
  assign local_fp_wake = '{default: '0};
  for (genvar p = 0; p < CompletionPorts; p++) begin : g_completion
    assign completion[p] = p == completion_memory_port(CoreConfig) ? exu_ioq_bcast : '0;
  end
  `include "tb_lsu_integer_reads.svh"
rapt_lsu #(
      .LateOperands(1'b1)
  ) dut (
      .int_source_regs(test_int_sources),
      .operand_read_address(test_operand_address),
      .operand_read_value(test_operand_value),
      .operand_read_valid(test_operand_valid),
      .wb_accept(1'b1),
      .cancel_pending(1'b0),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .lsu_younger_busy(),
      .*
  );
  rapt_l1d #(
      .LineRefill(0),
      .L2Tlb(1)
  ) cache (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(tlb_req[1]),
      .l2tlb_ready_i(tlb_ready[1]),
      .l2tlb_rsp_i(tlb_rsp[1]),
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_idle(),
      .writeback_error(),
      .writeback_drain(1'b0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .exu_l1d,
      .l1d_bus,
      .coherent_addr('0),






      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0)
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  int delay_left = 0, walks = 0, reads = 0, io_reads = 0, b_retries = 0;
  logic pending_ptw;
  logic [XLEN-1:0] pending_data, expected[2];
  logic [1:0] completed = 0;
  function automatic logic [XLEN-1:0] bytes_at(input logic [XLEN-1:0] a);
    logic [XLEN-1:0] result;
    for (int b = 0; b < Bytes; b++) result[b*8+:8] = 8'(a + XLEN'(b)) ^ 8'h5a;
    return result;
  endfunction
  assign l1d_bus.rready = !reset && delay_left == 0;
  assign l1d_bus.idle = delay_left == 0;
  assign l1d_bus.rerr = 0;
  assign l1d_bus.ptw_rerr = 0;
  assign l1d_bus.rlast = 1;
  assign l1d_bus.r_mshr = 0;
  assign l1d_bus.r_mshr_id = 0;
  assign l1d_bus.wready = l1d_bus.wvalid;
  assign l1d_bus.werr = 0;
  assign l1d_bus.posted_busy = 0;
  assign l1d_bus.posted_error = 0;
  assign l1d_bus.posted_error_addr = 0;
  assign l1d_bus.difftest_skip = 0;
  always @(posedge clock) begin
    if (reset) begin
      delay_left <= 0;
      walks <= 0;
      reads <= 0;
      io_reads <= 0;
      b_retries <= 0;
      completed <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (dut.exu_lsu.rvalid_b && dut.exu_lsu.rretry_b) b_retries <= b_retries + 1;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        check(!l1d_bus.ar_mshr, "scalar test unexpectedly allocated a refill");
        pending_ptw <= l1d_bus.ar_ptw;
        // A root leaf maps VA 0x40000000 to the RAM superpage 0x80000000.
        pending_data <= l1d_bus.ar_ptw ? XLEN'('h200000cf) : bytes_at(
            l1d_bus.araddr & ~XLEN'(Bytes - 1)
        );
        delay_left <= 8;
        if (l1d_bus.ar_ptw) walks <= walks + 1;
        else begin
          reads <= reads + 1;
          if (l1d_bus.araddr == XLEN'('h10000000)) begin
            check(completed[0] && cmu_bcast.rob_head == 1 && lsu_l1d.ordered,
                  "device read escaped before its ROB/SQ release");
            io_reads <= io_reads + 1;
          end
        end
      end else if (delay_left > 0) begin
        delay_left <= delay_left - 1;
        if (delay_left == 1) begin
          l1d_bus.rdata <= pending_data;
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
        end
      end
      if (exu_ioq_bcast.valid) begin
        check(exu_ioq_bcast.dest < 2 && !exu_ioq_bcast.trap,
              "load response trapped or changed owner");
        check(!completed[exu_ioq_bcast.dest[0]], "duplicate load response");
        check(exu_ioq_bcast.result == expected[exu_ioq_bcast.dest[0]],
              "wrong split/translated data");
        completed[exu_ioq_bcast.dest[0]] <= 1;
        cmu_bcast.rob_head <= exu_ioq_bcast.dest + 1'b1;
      end
    end
  end
  task automatic boot(input bit translated);
    reset = 1;
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b1);
    csr_bcast.dmmu_en = translated;
    csr_bcast.satp_ppn = 'h80001;
    dispatch = '{default: '0};
    disp_ioq.accept = '{default: 0};
    rou_lsu.store = 0;
    rou_lsu.valid = 0;
    rou_lsu.dest = 0;
    rou_lsu.sq_vaddr = 0;
    rou_lsu.pc = 0;
    rou_lsu.second_store = '0;
    rou_lsu.second_dest = '0;
    rou_lsu.second_sq_vaddr = '0;
    pmp_update.addr_we = 0;
    pmp_update.addr_idx = 0;
    pmp_update.raw_addr = 0;
    pmp_update.napot_mask = 0;
    pmp_update.cfg_we = 0;
    pmp_update.cfg_r = 0;
    pmp_update.cfg_w = 0;
    pmp_update.cfg_x = 0;
    pmp_update.cfg_l = 0;
    pmp_update.mode_off = '1;
    pmp_update.mode_tor = 0;
    pmp_update.mode_na4 = 0;
    pmp_update.mode_napot = 0;
    repeat (4) @(negedge clock);
    reset = 0;
  endtask
  task automatic pair(input logic [XLEN-1:0] a, b, input bit device = 0);
    @(negedge clock);
    for (int s = 0; s < 2; s++) begin
      dispatch[s] = '0;
      dispatch[s].uop.execute.memory.load = 1;
      dispatch[s].uop.execute.int_op.alu = (device && s == 1) ?
      `RAPT_ALU_LBU_
          : XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
      dispatch[s].uop.rd = 5'(10+s);
      dispatch[s].op1 = s == 0 ? a : b;
      dispatch[s].prd = phys_reg_t'(10+s);
      dispatch[s].dest = $bits(dispatch[s].dest)'(s);
      disp_ioq.accept[s] = 1;
    end
    @(negedge clock);
    disp_ioq.accept = '{default: 0};
    dispatch = '{default: '0};
    for (int n = 0; n < 300 && completed != 2'b11; n++) @(negedge clock);
    check(completed == 2'b11, "back-to-back requests did not complete");
    repeat (5) @(negedge clock);
  endtask
  initial begin
    boot(0);
    expected[0] = bytes_at(XLEN'('h80002001));
    expected[1] = bytes_at(XLEN'('h80003001));
    pair(XLEN'('h80002001), XLEN'('h80003001));
    check(b_retries != 0 && reads == 4, "split loads did not exercise B fallback and A beats");
    $display("PASS: B1 RV%0d A split and B split retry preserve ownership/data", XLEN);

    boot(1);
    expected[0] = bytes_at(XLEN'('h80004000));
    expected[1] = bytes_at(XLEN'('h80005000));
    pair(XLEN'('h40004000), XLEN'('h40005000));
    check(walks >= 1 && reads == 2, "back-to-back IOQ loads did not traverse DPTW");
    $display("PASS: B1 RV%0d DPTW and back-to-back IOQ loads", XLEN);

    boot(0);
    expected[0] = bytes_at(XLEN'('h80006000));
    expected[1] = XLEN'('h5a);
    pair(XLEN'('h80006000), XLEN'('h10000000), 1);
    check(io_reads == 1 && reads == 2, "MMIO load was skipped or duplicated");
    $display("PASS: B1 RV%0d registered ROB release orders the single MMIO read", XLEN);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "B1 request boundary timeout");
  end
endmodule
`undef TB_LSU_CACHE_EXTERNAL_BUS

// ---- tb_split_load_fault_reset ----
module tb_split_load_fault_reset;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  localparam int WB = XLEN / 8;
  localparam logic [XLEN-1:0] Base = XLEN'('h80001000);
  `include "tb_lsu_harness.svh"
  int cases = 0;

  task automatic start_load(input bit fp);
    csr_bcast.dmmu_en = 1;
    exu_lsu.fp_rdata64_req = fp;
    exu_lsu.raddr = Base + XLEN'(WB - 1);
    exu_lsu.rvalid = 1;
    exu_lsu.ordered = 1;
  endtask
  task automatic complete_load(input bit fp, input int bad_beat, input logic [XLEN-1:0] cause);
    int beats;
    beats = (WB - 1 + (fp ? 8 : 4) + WB - 1) / WB;
    start_load(fp);
    for (int b = 0; b < beats; b++) begin
      #1;
      check(lsu_l1d.rvalid && !exu_lsu.rready, "missing split beat");
      lsu_l1d.rdata = {WB{8'h22}};
      lsu_l1d.trap = b == bad_beat;
      // Nonfault beats deliberately carry a different, nonzero cause.
      lsu_l1d.cause = b == bad_beat ? cause : XLEN'(31);
      lsu_l1d.rready = 1;
      tick(1);
      lsu_l1d.rready = 0;
      lsu_l1d.trap = 0;
      lsu_l1d.cause = XLEN'(7);
      if (b == bad_beat) break;
    end
    #1;
    check(exu_lsu.rready && exu_lsu.trap == (bad_beat >= 0), "stale/missing split fault");
    if (bad_beat >= 0) begin
      check(exu_lsu.cause == cause, "wrong split fault cause");
      check(exu_lsu.tval == (bad_beat == 0 ? Base + XLEN'(WB - 1) : Base + XLEN'(bad_beat * WB)),
            "wrong split fault address");
    end else if (fp) begin
      check(exu_lsu.fp_rdata64_valid && exu_lsu.fp_rdata64 == 64'h2222222222222222,
            "successful FLD lost data after stale fault");
    end else check(exu_lsu.rdata == XLEN'('h22222222), "successful LW lost data");
    cases++;
  endtask
  initial begin
    init_lsu_inputs(0, 0, 0);
    tick(3);
    reset = 0;
    for (int fp = 0; fp < 2; fp++) begin
      automatic int beats = (WB - 1 + (fp != 0 ? 8 : 4) + WB - 1) / WB;
      for (int bad = 0; bad < beats; bad++) begin
        for (int cancel = 0; cancel < 4; cancel++) begin
          complete_load(1'(fp), bad, XLEN'(bad % 2 == 0 ? 13 : 5));
          // Old cause remains stored across completion, flush, retry or reset.
          @(negedge clock);
          reset = cancel == 1;
          cmu_bcast.flush_pipe = cancel == 2;
          lsu_l1d.rretry = cancel == 3;
          tick(1);
          exu_lsu.rvalid = 0;
          reset = 0;
          cmu_bcast.flush_pipe = 0;
          lsu_l1d.rretry = 0;
          tick(1);
          check(!exu_lsu.trap && !lsu_l1d.rvalid, "cancel exposed old split exception");
          complete_load(1'(fp), -1, '0);
          tick(1);
          exu_lsu.rvalid = 0;
          tick(1);
        end
      end
    end
    $display("PASS: split cause reset/flush/retry and success/fault alternation XLEN=%0d cases=%0d",
             XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_split_load_retry ----
module tb_split_load_retry;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LsuTbSqSize = `RAPT_SQ_SIZE;
  localparam int WB = XLEN / 8;
  localparam logic [XLEN-1:0] Base = XLEN'('h80001000);
  `include "tb_lsu_harness.svh"
  int cases = 0;
  initial begin
    for (int fp = 0; fp < 2; fp++) begin
      automatic int beats = (WB - 1 + (fp != 0 ? 8 : 4) + WB - 1) / WB;
      for (int deferred_beat = 0; deferred_beat < beats; deferred_beat++) begin
        reset = 1;
        init_lsu_inputs(0, 0, 0);
        exu_lsu.fp_rdata64_req = 1'(fp);
        tick(3);
        reset = 0;
        csr_bcast.dmmu_en = 1;
        exu_lsu.raddr = Base + XLEN'(WB - 1);
        exu_lsu.rvalid = 1;
        for (int b = 0; b < deferred_beat; b++) begin
          #1;
          check(lsu_l1d.rvalid && !exu_lsu.rready, "missing pre-retry split beat");
          lsu_l1d.rdata = '1;
          lsu_l1d.rready = 1;
          tick(1);
          lsu_l1d.rready = 0;
        end
        lsu_l1d.rretry = 1;
        #1;
        check(exu_lsu.rretry && !exu_lsu.rready && !exu_lsu.trap,
              "split retry was lost or completed the instruction");
        tick(1);
        lsu_l1d.rretry = 0;
        exu_lsu.rvalid = 0;
        tick(1);
        check(dut.ma_state == 0 && !lsu_l1d.rvalid, "retry left a split owner behind");
        // Another aligned instruction must be able to use the released slot.
        exu_lsu.fp_rdata64_req = 0;
        exu_lsu.raddr = Base + XLEN'('h100);
        exu_lsu.rvalid = 1;
        lsu_l1d.rdata = XLEN'('h11223344);
        lsu_l1d.rready = 1;
        #1;
        check(exu_lsu.rready && exu_lsu.rdata == XLEN'('h11223344),
              "aligned follower consumed stale split state");
        tick(1);
        lsu_l1d.rready = 0;
        exu_lsu.rvalid = 0;
        tick(1);
        exu_lsu.fp_rdata64_req = 1'(fp);
        exu_lsu.raddr = Base + XLEN'(WB - 1);
        exu_lsu.ordered = 1;
        exu_lsu.rvalid = 1;
        for (int b = 0; b < beats; b++) begin
          #1;
          check(lsu_l1d.rvalid && lsu_l1d.raddr == Base + XLEN'(b * WB),
                "retry did not restart from the original first beat");
          check(!exu_lsu.rready, "split load completed before the last beat");
          lsu_l1d.rdata = {WB{8'h11}};
          lsu_l1d.rready = 1;
          tick(1);
          lsu_l1d.rready = 0;
        end
        #1;
        check(exu_lsu.rready && !exu_lsu.trap, "replayed split load did not complete");
        if (fp != 0)
          check(exu_lsu.fp_rdata64_valid && exu_lsu.fp_rdata64 == 64'h1111111111111111,
                "replayed FLD retained pre-retry bytes");
        else check(exu_lsu.rdata == XLEN'('h11111111), "replayed LW retained pre-retry bytes");
        tick(1);
        exu_lsu.rvalid = 0;
        tick(1);
        cases++;
      end
    end
    $display("PASS: split LW/FLD retry at every beat XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_translated_atomics ----
// Real IOQ -> SQ -> L1D -> PTW chain, with delayed memory and MMIO reads.
module tb_translated_atomics;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] VA = XLEN'('h40001000);
  localparam logic [XLEN-1:0] PA = XLEN'('h80001000);
  localparam logic [31:0] RootPage = 'h80003;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  l1d_bus_if l1d_bus ();
  rou_cmu_if rou_cmu ();
  rou_lsu_if rou_lsu ();
  fpr_if fpr ();
  dpu_ioq_if disp_ioq ();
  rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
  rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t exu_ioq_bcast, producer;
  logic pmu_sq_full;
  for (genvar i = 0; i < rapt_pkg::CompletionPorts; i++) begin
    assign completion[i] = i == 0 ? producer : i == rapt_pkg::completion_memory_port(
        rapt_pkg::CoreConfig
    ) ? exu_ioq_bcast : '0;
  end
  rapt_pkg::completion_t local_fp_wake[rapt_pkg::CompletionPorts];
  assign local_fp_wake = '{default: '0};
  `include "tb_lsu_integer_reads.svh"
rapt_lsu #(
      .LateOperands(1'b1)
  ) dut (
      .int_source_regs(test_int_sources),
      .operand_read_address(test_operand_address),
      .operand_read_value(test_operand_value),
      .operand_read_valid(test_operand_valid),
      .wb_accept(1'b1),
      .cancel_pending(1'b0),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .lsu_younger_busy(),
      .*
  );
  rapt_l1d #(
      .LineRefill(0)
  ) cache (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i  (rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .clock,
      .reset,
      .cmu_bcast,
      .lsu_l1d,
      .l1d_bus,
      .csr_bcast,
      .pmp_update,
      .exu_l1d
  ,
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_addr('0),
      .probe_valid_i(1'b0),
      .probe_addr_i('0),
      .probe_release_ready_i(1'b0),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .writeback_drain(1'b0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0)
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  logic [7:0] memory_bytes[64];
  int delay_left = 0, cases = 0, owner = 1;
  bit pending_ptw, user_leaf;
  logic [XLEN-1:0] pending_data;
  assign l1d_bus.rready = delay_left == 0;
  assign l1d_bus.idle = delay_left == 0;
  assign l1d_bus.r_mshr = 0;
  assign l1d_bus.r_mshr_id = 0;
  assign l1d_bus.posted_busy = 0;
  assign l1d_bus.posted_error = 0;
  assign l1d_bus.posted_error_addr = 0;
  always @(posedge clock) begin
    if (reset) begin
      delay_left <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        pending_ptw <= l1d_bus.ar_ptw;
        delay_left <= 3;
        if (l1d_bus.ar_ptw) pending_data <= user_leaf ? XLEN'('h200000df) : XLEN'('h200000cf);
        else begin
          check(l1d_bus.araddr >= PA && l1d_bus.araddr < PA + 64,
                "atomic/split request used the wrong physical address");
          for (int b = 0; b < XLEN / 8; b++)
          pending_data[b*8+:8] <= memory_bytes[(int'(l1d_bus.araddr-PA)&~(XLEN/8-1))+b];
        end
      end else if (delay_left != 0) begin
        delay_left <= delay_left - 1;
        if (delay_left == 1) begin
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
          l1d_bus.rdata <= pending_data;
        end
      end
      if (l1d_bus.wvalid && l1d_bus.wready) begin
        check(l1d_bus.awaddr >= PA && l1d_bus.awaddr < PA + 64,
              "atomic store used the wrong physical address");
        for (int b = 0; b < XLEN / 8; b++)
        if (l1d_bus.wstrb[b]) memory_bytes[int'(l1d_bus.awaddr-PA)+b] <= l1d_bus.wdata[b*8+:8];
      end
    end
  end

  task automatic operation(input logic [5:0] op, input bit load, store, atomic_op,
                           input logic [XLEN-1:0] addr, operand, expected,
                           input int expected_fault = 0);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = load;
    dispatch[0].uop.execute.memory.store = store;
    dispatch[0].uop.execute.memory.atomic = atomic_op;
    dispatch[0].uop.execute.int_op.alu = op;
    dispatch[0].uop.execute.int_op.word = atomic_op;
    dispatch[0].uop.rd = 5;
    dispatch[0].prd = 9;
    dispatch[0].dest = $bits(dispatch[0].dest)'(owner);
    dispatch[0].op1 = addr;
    dispatch[0].op2 = operand;
    cmu_bcast.rob_head = $bits(cmu_bcast.rob_head)'(owner);
    disp_ioq.accept[0] = 1;
    tick(1);
    disp_ioq.accept[0] = 0;
    for (int n = 0; n < 200 && !exu_ioq_bcast.valid; n++) tick(1);
    check(exu_ioq_bcast.valid && exu_ioq_bcast.trap == (expected_fault != 0), $sformatf(
          "translated completion missing case=%0d op=%h cause=%h state=%h",
          cases,
          op,
          exu_ioq_bcast.cause,
          cache.l1d_state
          ));
    if (expected_fault != 0) begin
      check(exu_ioq_bcast.cause == XLEN'(expected_fault) && exu_ioq_bcast.tval == addr,
            "translated fault lost its cause or original virtual tval at completion");
    end else begin
      check(exu_ioq_bcast.result == expected, $sformatf(
            "translated op=%h returned %h, expected %h", op, exu_ioq_bcast.result, expected));
    end
    if (store) begin
      check(exu_ioq_bcast.wen && exu_ioq_bcast.sq_waddr == PA,
            "translated atomic lost its store handoff");
    end
    tick(1);
    if (store) begin
      rou_lsu.dest = $bits(rou_lsu.dest)'(owner);
      rou_lsu.sq_vaddr = addr;
      rou_lsu.valid = 1;
      rou_lsu.store = 1;
      tick(1);
      rou_lsu.valid = 0;
      rou_lsu.store = 0;
      for (int n = 0; n < 100 && !rou_lsu.sq_empty; n++) tick(1);
      check(rou_lsu.sq_empty, "translated atomic store did not drain");
    end
    tick(4);
    check(!exu_ioq_bcast.valid, "translated operation completed twice");
    owner++;
    cases++;
  endtask

  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b1);
    producer = '0;
    foreach (dispatch[i]) dispatch[i] = '0;
    disp_ioq.accept[0] = 0;
    disp_ioq.accept[1] = 0;
    fpr.ioq_rdata = 0;
    fpr.ioq_rvalid = 1'b1;
    rou_lsu.store = 0;
    rou_lsu.dest = 0;
    rou_lsu.sq_vaddr = 0;
    rou_lsu.pc = 0;
    rou_lsu.second_store = '0;
    rou_lsu.second_dest = '0;
    rou_lsu.second_sq_vaddr = '0;
    rou_lsu.valid = 0;
    rou_cmu.slot = '{default:'0};
    rou_cmu.atomic_sc = 0;
    rou_cmu.fence_time = 0;
    rou_cmu.cbo_inval = 0;
    rou_cmu.cbo_block = '0;
    rou_cmu.flush_pipe = 0;
    pmp_update.addr_we = 0;
    pmp_update.addr_idx = 0;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 0;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.cfg_x = 1;
    pmp_update.cfg_l = 0;
    pmp_update.mode_off = '1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_tor = 0;
    pmp_update.mode_na4 = 0;
    pmp_update.mode_napot = 1;
    l1d_bus.rerr = 0;
    l1d_bus.ptw_rerr = 0;
    l1d_bus.rlast = 1;
    l1d_bus.difftest_skip = 0;
    l1d_bus.wready = 1;
    l1d_bus.werr = 0;
    tick(3);
    reset = 0;
    pmp_update.addr_we = 1;
    pmp_update.cfg_we = 1;
    tick(1);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    csr_bcast.mprv = 1;
    csr_bcast.mpp = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = $bits(csr_bcast.satp_ppn)'(RootPage);
    csr_bcast.menvcfg_pbmte = 0;
    for (int b = 0; b < 64; b++) memory_bytes[b] = 0;
    memory_bytes[0] = 7;
    for (int b = 0; b < 16; b++) memory_bytes[16+b] = 8'((b + 1) * 17);
    operation(`RAPT_ATO_LR__, 1, 0, 1, VA, 0, 7);
    check(exu_l1d.reservation_valid && exu_l1d.reservation == PA,
          "LR reserved its VA instead of its PA");
    operation(`RAPT_ATO_SC__, 0, 1, 1, VA, 9, 0);
    check(!exu_l1d.reservation_valid, "SC retained its reservation");
    operation(`RAPT_ALU_LW__, 1, 0, 0, VA, 0, 9);
    operation(`RAPT_ATO_ADD_, 1, 1, 1, VA, 3, 9);
    operation(`RAPT_ALU_LW__, 1, 0, 0, VA, 0, 12);
    operation(`RAPT_ALU_LW__, 1, 0, 0, VA + 16 + XLEN / 8 - 1, 0,
              XLEN == 64 ? XLEN'(64'hffffffffbbaa9988) : XLEN'('h77665544));
    // Keep the root table readable and deny the cached data page. Observe
    // access and page faults at the IOQ after actual walks and a full fence.
    pmp_update.raw_addr = $bits(pmp_update.raw_addr)'((RootPage << 10) | 'h1ff);
    pmp_update.napot_mask = $bits(pmp_update.napot_mask)'('h3ff);
    pmp_update.addr_we = 1;
    tick(1);
    pmp_update.addr_we = 0;
    operation(`RAPT_ALU_LW__, 1, 0, 0, VA, 0, 0, 5);
    user_leaf = 1;
    cmu_bcast.fence_time = 1;
    cmu_bcast.sfence_valid = 1;
    cmu_bcast.sfence_all_vpn = 1;
    cmu_bcast.sfence_all_asid = 1;
    tick(1);
    cmu_bcast.fence_time = 0;
    cmu_bcast.sfence_valid = 0;
    operation(`RAPT_ALU_LW__, 1, 0, 0, VA, 0, 0, 13);
    $display("PASS: translated IOQ/SQ/L1D LR/SC/AMO/split XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_translated_load_pipeline ----
`include "tb_l1d_unused_release_ports.svh"

module tb_translated_load_pipeline;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] VA = XLEN'('h40000120);
  localparam logic [XLEN-1:0] PA = XLEN'('h80000120);
  localparam logic [XLEN-1:0] Value = XLEN'('h76543210);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  int delay_left = 0, data_reads = 0, walks = 0, cases = 0;
  localparam logic [XLEN-1:0] OlderVa = VA + 'h1040;
  localparam logic [XLEN-1:0] OlderPa = PA + 'h2040;
  bit pending_ptw, invalid_leaf;
  logic [XLEN-1:0] pending_data;
  assign l1d_bus.rready = delay_left == 0;
  assign l1d_bus.idle = delay_left == 0;
  assign l1d_bus.rerr = 0;
  assign l1d_bus.ptw_rerr = 0;
  assign l1d_bus.rlast = 1;
  assign l1d_bus.r_mshr = 0;
  assign l1d_bus.r_mshr_id = 0;
  assign l1d_bus.wready = 1;
  assign l1d_bus.werr = 0;
  assign l1d_bus.difftest_skip = 0;
  assign l1d_bus.posted_busy = 0;
  assign l1d_bus.posted_error = 0;
  assign l1d_bus.posted_error_addr = 0;
  always @(posedge clock) begin
    if (reset) begin
      delay_left <= 0;
      data_reads <= 0;
      walks <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        pending_ptw <= l1d_bus.ar_ptw;
        // A root-level leaf maps VA to the aligned RAM superpage on both XLENs.
        pending_data <= l1d_bus.ar_ptw ? (invalid_leaf ? '0 : XLEN'('h200000cf)) : Value;
        delay_left <= l1d_bus.araddr == OlderPa ? 12 : 3;
        if (l1d_bus.ar_ptw) walks <= walks + 1;
        else begin
          check(l1d_bus.araddr inside {PA, OlderPa},
                "load issued the virtual or wrong physical address");
          data_reads <= data_reads + 1;
        end
      end else if (delay_left != 0) begin
        delay_left <= delay_left - 1;
        if (delay_left == 1) begin
          l1d_bus.rdata <= pending_data;
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
        end
      end
    end
  end

  task automatic pmp_read(input bit allow_read, input bit first_two_pages = 0);
    pmp_update.addr_we = 1;
    // An 8 KiB NAPOT range covers the first data page and the root page table.
    pmp_update.raw_addr = first_two_pages ? $bits(pmp_update.raw_addr)'('h200003ff) : '1;
    pmp_update.napot_mask = first_two_pages ? $bits(pmp_update.napot_mask)'('h7ff) : '1;
    pmp_update.cfg_we = 1;
    pmp_update.cfg_r = `RAPT_PMP_NUM'(allow_read);
    pmp_update.cfg_w = 1;
    pmp_update.mode_off = '1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_napot = 1;
    tick(1);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    tick(1);
  endtask

  task automatic boot;
    reset = 1;
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    tick(3);
    reset = 0;
    tick(1);
    pmp_read(1);
    csr_bcast.satp_ppn = 'h80001;
  endtask

  task automatic translate(input logic [6:0] flags, input logic [1:0] pbmt);
    csr_bcast.priv = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.menvcfg_pbmte = 1;
    dut.u_dtlb.valid[tlb_slot(VA >> 12)] = 1;
    dut.u_dtlb.vtags[tlb_slot(VA >> 12)] = $bits(dut.u_dtlb.vtags[0])'(VA >> 12);
    dut.u_dtlb.ptags[tlb_slot(VA >> 12)] = $bits(dut.u_dtlb.ptags[0])'(PA >> 12);
    dut.u_dtlb.asids[tlb_slot(VA >> 12)] = 0;
    dut.u_dtlb.ptes[tlb_slot(VA >> 12)] = flags;
    dut.u_dtlb.pbmts[tlb_slot(VA >> 12)] = pbmt;
    dut.u_dtlb.verdicts[tlb_slot(VA >> 12)] = '0;
  endtask

  task automatic request(input bit translated);
    lsu_l1d.raddr = translated ? VA : PA;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    tick(1);
    check(dut.l1d_addr == PA || dut.l1d_state == 3'b100,
          "request failed to register its physical address or start a walk");
  endtask

  task automatic finish_load(input int fault, input logic [XLEN-1:0] fault_va = VA);
    for (int n = 0; n < 100 && !lsu_l1d.rready; n++) tick(1);
    check(lsu_l1d.rready, "translated request timed out");
    check(lsu_l1d.trap == (fault != 0), "unexpected translated load fault policy");
    if (fault != 0) begin
      check(lsu_l1d.cause == XLEN'(fault) && dut.rec_addr == fault_va,
            "translated fault lost cause or virtual tval owner");
    end else check(lsu_l1d.rdata == Value, "translated load consumed the wrong SRAM word");
    tick(1);
    lsu_l1d.rvalid = 0;
    tick(3);
  endtask

  task automatic warm;
    request(0);
    finish_load(0);
    check(data_reads == 1, "warm-up did not fill the cache");
  endtask

  // Exercise the actual two-cycle SRAM/DTLB path. The bus accepts the
  // older translated miss but withholds its response until after B returns.
  task automatic translated_hum;
    int slot;
    slot = `RAPT_DTLB_WAYS == 0 ? 1 : tlb_slot(OlderVa >> 12);
    boot();
    warm();
    translate(7'b1100011, 0);
    dut.u_dtlb.verdicts[tlb_slot(VA >> 12)] = 10'b1000101011;
    dut.u_dtlb.valid[slot] = 1;
    dut.u_dtlb.vtags[slot] = $bits(dut.u_dtlb.vtags[0])'(OlderVa >> 12);
    dut.u_dtlb.ptags[slot] = $bits(dut.u_dtlb.ptags[0])'(OlderPa >> 12);
    dut.u_dtlb.ptes[slot] = 7'b1100011;
    dut.u_dtlb.asids[slot] = 0;
    dut.u_dtlb.pbmts[slot] = 0;
    dut.u_dtlb.verdicts[slot] = dut.u_dtlb.verdicts[tlb_slot(VA >> 12)];
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr = OlderVa;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    for (int n = 0; n < 12 && data_reads != 2; n++) tick(1);
    check(data_reads == 2 && delay_left > 2, "older translated miss failed to reach memory");
    lsu_l1d.rvalid_b = 1;
    lsu_l1d.raddr_b = VA;
    lsu_l1d.ralu_b = `RAPT_ALU_LW__;
    tick(1);
    check(lsu_l1d.rready_b && !lsu_l1d.rretry_b && lsu_l1d.rdata_b == Value,
          "translated B hit lost its physical cache word");
    check(!lsu_l1d.rready && delay_left > 0 && dut.l1d_addr == OlderPa,
          "older miss lost its address or completed before B");
    tick(1);
    lsu_l1d.rvalid_b = 0;
    finish_load(0);
    check(walks == 0 && data_reads == 2, "B initiated a memory transaction");
    cases++;
  endtask

  task automatic translated_retry(input logic [6:0] flags, input bit mapped, input bit readable,
                                  input int fault);
    int slot;
    slot = tlb_slot(VA >> 12);
    boot();
    warm();
    translate(flags, 0);
    csr_bcast.priv = `RAPT_PRIV_U;
    dut.u_dtlb.valid[slot] = mapped;
    dut.u_dtlb.verdicts[slot] = 10'b1000101001;
    dut.u_dtlb.verdicts[slot][dut.VRead] = readable;
    invalid_leaf = !mapped;
    lsu_l1d.rvalid_b = 1;
    lsu_l1d.raddr_b = VA;
    lsu_l1d.ralu_b = `RAPT_ALU_LW__;
    tick(1);
    check(lsu_l1d.rretry_b && !lsu_l1d.rready_b && !lsu_l1d.trap,
          "denied translated B access did not retry");
    check(!dut.ptw_req && !dut.mshr_lookup && !l1d_bus.arvalid && dut.l1d_state == 0,
          "B retry acquired a memory owner");
    tick(1);
    lsu_l1d.rvalid_b = 0;
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr = VA;
    finish_load(fault);
    check(data_reads == 1 && walks == int'(!mapped), "wrong transaction count on replay");
    invalid_leaf = 0;
    cases++;
  endtask

  task automatic idle_probe(input bit accept, input bit invalidate);
    lsu_l1d.rvalid_b = 1;
    lsu_l1d.ralu_b = `RAPT_ALU_LW__;
    lsu_l1d.raddr_b = VA;
    tick(1);
    cmu_bcast.sfence_valid = invalidate;
    #1;
    check(lsu_l1d.rready_b == accept && lsu_l1d.rretry_b != accept, "wrong translated B admission");
    if (accept) check(lsu_l1d.rdata_b == Value, "wrong translated B data");
    check(!lsu_l1d.trap && !dut.ptw_req && !dut.mshr_lookup && !l1d_bus.arvalid,
          "idle B probe acquired a memory owner");
    tick(1);
    cmu_bcast.sfence_valid = 0;
    lsu_l1d.rvalid_b = 0;
    cases++;
  endtask

  initial begin
    translated_hum();
    boot();
    warm();
    translate(7'b0101100, 0);
    dut.u_dtlb.verdicts[tlb_slot(VA >> 12)] = 10'b1000101011;
    csr_bcast.mxr = 1;
    csr_bcast.sum = 1;
    idle_probe(1, 0);
    csr_bcast.sum = 0;
    idle_probe(0, 0);
    csr_bcast.sum = 1;
    csr_bcast.satp_asid = 1;
    idle_probe(0, 0);
    csr_bcast.satp_asid = 0;
    dut.u_dtlb.pbmts[tlb_slot(VA >> 12)] = 1;
    idle_probe(0, 0);
    dut.u_dtlb.pbmts[tlb_slot(VA>>12)] = 0;
    idle_probe(0, 1);

    translated_retry(7'b0100001, 1, 1, 13);  // Supervisor page
    translated_retry(7'b0101100, 1, 1, 13);  // Execute only, MXR clear
    translated_retry(7'b0001001, 1, 1, 13);  // Accessed clear
    translated_retry(7'b0101001, 0, 1, 13);  // Walk finds an invalid PTE
    translated_retry(7'b0101001, 1, 0, 5);  // Uniform page denies PMP read
    boot();
    warm();
    translate(7'b1100011, 0);
    request(1);
    check(!lsu_l1d.trap, "TLB hit faulted");
    // The PA and original VA are independent of the following live request.
    lsu_l1d.raddr = XLEN'('hdead0000);
    #1;
    check(dut.perm_base_addr == PA, "live VA leaked into registered permission address");
    lsu_l1d.raddr = VA;
    finish_load(0);
    check(data_reads == 1, "translated cache hit missed");
    cases++;

    boot();
    translate(7'b1100011, 0);
    pmp_read(0);
    request(1);
    finish_load(5);
    check(data_reads == 0, "PMP denial issued a data read");
    cases++;

    boot();
    // U-page access from S without SUM must remain a page fault, ahead of PMP.
    pmp_read(0);
    translate(7'b1101011, 0);
    request(1);
    finish_load(13);
    check(data_reads == 0, "TLB page fault issued a data read");
    cases++;

    boot();
    pmp_read(1, 1);
    csr_bcast.priv = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    lsu_l1d.raddr = VA;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    finish_load(0);
    check(walks == 1 && data_reads == 1, "PTW-completed load did not use its translation");
    lsu_l1d.raddr = VA + 'h2000;
    lsu_l1d.rvalid = 1;
    #1;
    check(dut.raw_tlb_hit && dut.dtlb_ptag == (PA + 'h2000) >> 12,
          "root-level DTLB fill did not translate a sibling");
    check(!dut.cached_load_check, "sibling used the allowed fill page's PMP decision");
    finish_load(5, VA + 'h2000);
    check(walks == 1 && data_reads == 1, "PMP-denied sibling rewalked or accessed memory");
    cases++;

    boot();
    warm();
    translate(7'b1100011, 0);
    request(1);
    cmu_bcast.flush_pipe = 1;
    lsu_l1d.rvalid = 0;
    #1;
    check(!lsu_l1d.rready && !l1d_bus.arvalid, "flush leaked a translated completion");
    tick(1);
    cmu_bcast.flush_pipe = 0;
    tick(3);
    check(dut.l1d_state == 0 && data_reads == 1, "flush failed to discard the captured load");
    cases++;

    boot();
    warm();
    translate(7'b1100011, 0);
    force dut.ptw_arvalid = 1;
    force dut.ptw_araddr = '0;
    request(1);
    repeat (3) begin
      check(!lsu_l1d.rready && !lsu_l1d.trap, "load consumed the walker's permission");
      tick(1);
    end
    release dut.ptw_arvalid;
    release dut.ptw_araddr;
    finish_load(0);
    cases++;

    boot();
    warm();
    translate(7'b1100011, 0);
    lsu_l1d.atomic_lock = 1;
    request(1);
    finish_load(0);
    check(exu_l1d.reservation_valid && exu_l1d.reservation == PA,
          "translated LR did not reserve the physical address");
    exu_l1d.reservation_clear = 1;
    tick(1);
    check(!exu_l1d.reservation_valid, "SC reservation clear failed");
    cases++;

    boot();
    translate(7'b1100011, 0);
    lsu_l1d.rcheck_valid = 1;
    lsu_l1d.rcheck_offset = 1;
    lsu_l1d.rcheck_size_m1 = 2;
    lsu_l1d.rorig_size_m1 = 3;
    lsu_l1d.rmisaligned = 1;
    request(1);
    check(dut.perm_load_addr == PA + 1 && dut.perm_load_size_m1 == 2,
          "split fragment lost registered extent");
    finish_load(0);
    cases++;

    for (int pbmt = 1; pbmt <= 2; pbmt++) begin
      boot();
      warm();
      translate(7'b1100011, 2'(pbmt));
      request(1);
      finish_load(0);
      check(data_reads == 2, "NC/IO translated load incorrectly used a cache hit");
      cases++;
    end
    boot();
    translate(7'b1100011, 2'b10);
    lsu_l1d.rmisaligned = 1;
    request(1);
    finish_load(5);
    check(data_reads == 0, "misaligned translated IO load issued a bus read");
    cases++;
    // A captured translated A request retains its context while a bare B
    // request selects another SRAM set and a store races the A hit.
    boot();
    warm();
    translate(7'b1100011, 0);
    request(1);
    csr_bcast.dmmu_en = 0;
    lsu_l1d.rvalid_b = 1;
    lsu_l1d.raddr_b = PA + 64;
    lsu_l1d.ralu_b = `RAPT_ALU_LW__;
    lsu_l1d.waddr = PA;
    lsu_l1d.wdata = XLEN'('h12345678);
    lsu_l1d.walu = `RAPT_SW_WSTRB;
    lsu_l1d.wvalid = 1;
    begin
      bit stored = 0, loaded = 0, armed = 0;
      for (int n = 0; n < 100 && !(stored && loaded && armed); n++) begin
        bit take_store, take_load;
        #1;
        take_store = lsu_l1d.wvalid && lsu_l1d.wready;
        take_load = lsu_l1d.rvalid && lsu_l1d.rready;
        armed |= dut.b_arm_ok;
        check(!lsu_l1d.rready_b, "B consumed A's data from another SRAM set");
        if (take_load) begin
          check(!lsu_l1d.trap && lsu_l1d.rdata == (stored ? XLEN'('h12345678) : Value),
                "store/A race consumed stale or wrong-set data");
        end
        tick(1);
        if (take_store) begin
          stored = 1;
          lsu_l1d.wvalid = 0;
        end
        if (take_load) begin
          loaded = 1;
          lsu_l1d.rvalid = 0;
        end
      end
      check(stored && loaded && armed, "store/load/B race failed to exercise all owners");
    end
    lsu_l1d.rvalid_b = 0;
    tick(3);
    cases++;
    $display("PASS: translated load pipeline XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_translated_mmio_retry ----
// Real IOQ -> SQ -> L1D -> PTW chain, with delayed memory and MMIO reads.
module tb_translated_mmio_retry;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] IoVA = XLEN'('h40000000);
  localparam logic [XLEN-1:0] IoPA = XLEN'('h10000000);
  localparam logic [XLEN-1:0] RamVA = XLEN'('h80001000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  l1d_bus_if l1d_bus ();
  rou_cmu_if rou_cmu ();
  rou_lsu_if rou_lsu ();
  fpr_if fpr ();
  dpu_ioq_if disp_ioq ();
  rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
  rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t exu_ioq_bcast, producer;
  logic pmu_sq_full;
  for (genvar i = 0; i < rapt_pkg::CompletionPorts; i++) begin
    assign completion[i] = i == 0 ? producer : i == rapt_pkg::completion_memory_port(
        rapt_pkg::CoreConfig
    ) ? exu_ioq_bcast : '0;
  end
  rapt_pkg::completion_t local_fp_wake[rapt_pkg::CompletionPorts];
  assign local_fp_wake = '{default: '0};
  `include "tb_lsu_integer_reads.svh"
rapt_lsu #(
      .LateOperands(1'b1)
  ) dut (
      .int_source_regs(test_int_sources),
      .operand_read_address(test_operand_address),
      .operand_read_value(test_operand_value),
      .operand_read_valid(test_operand_valid),
      .wb_accept(1'b1),
      .cancel_pending(1'b0),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .lsu_younger_busy(),
      .*
  );
  rapt_l1d #(
      .LineRefill(0)
  ) cache (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i  (rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .clock,
      .reset,
      .cmu_bcast,
      .lsu_l1d,
      .l1d_bus,
      .csr_bcast,
      .pmp_update,
      .exu_l1d
  ,
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_addr('0),
      .probe_valid_i(1'b0),
      .probe_addr_i('0),
      .probe_release_ready_i(1'b0),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .writeback_drain(1'b0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0)
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  int delay_left, mmio_reads, ram_reads, retries, commits;
  logic pending_ptw;
  logic [XLEN-1:0] pending_data;
  assign l1d_bus.rready = l1d_bus.arvalid && delay_left == 0;
  function automatic logic [XLEN-1:0] pte(input logic [XLEN-1:0] addr);
    if (XLEN == 32) begin
      case (addr)
        XLEN'('h80001400): return (IoPA >> 2) | XLEN'('hcf);
        XLEN'('h80001800): return XLEN'('h200000cf);
        default: return '0;
      endcase
    end else begin
      case (addr)
        XLEN'('h80001008): return XLEN'('h20000801); // next level at 80002000
        XLEN'('h80002000): return (IoPA >> 2) | XLEN'('hcf);
        XLEN'('h80001010): return XLEN'('h200000cf);
        default: return '0;
      endcase
    end
  endfunction
  always @(posedge clock) begin
    if (reset) begin
      delay_left <= 0;
      mmio_reads <= 0;
      ram_reads <= 0;
      retries <= 0;
      commits <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        pending_ptw <= l1d_bus.ar_ptw;
        pending_data <= l1d_bus.ar_ptw ? pte(
            l1d_bus.araddr
        ) : l1d_bus.araddr == IoPA ? XLEN'(7) : XLEN'('h12345678);
        delay_left <= 3;
        if (!l1d_bus.ar_ptw) begin
          if (l1d_bus.araddr == IoPA) begin
            check(lsu_l1d.ordered && cmu_bcast.rob_head == 4 && commits == 1,
                  "MMIO side effect before the older load completed");
            mmio_reads <= mmio_reads + 1;
          end else begin
            check(l1d_bus.araddr == RamVA, "unexpected data address");
            ram_reads <= ram_reads + 1;
          end
        end
      end else if (delay_left != 0) begin
        delay_left <= delay_left - 1;
        if (delay_left == 1) begin
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
          l1d_bus.rdata <= pending_data;
        end
      end
      if (lsu_l1d.rretry) begin
        check(!lsu_l1d.rready && !exu_ioq_bcast.valid, "retry produced a completion");
        check(dut.exu_lsu.rretry, "SQ failed to propagate retry");
        retries <= retries + 1;
      end
      if (exu_ioq_bcast.valid) begin
        check(!exu_ioq_bcast.trap, "translated load trapped");
        check(exu_ioq_bcast.dest == (commits == 0 ? 3 : 4), "completion order changed");
        check(exu_ioq_bcast.result == (commits == 0 ? XLEN'('h12345678) : XLEN'(7)),
              "completion data mismatch");
        commits <= commits + 1;
      end
    end
  end

  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b1);
    producer = '0;
    foreach (dispatch[i]) dispatch[i] = '0;
    disp_ioq.accept[0] = 0;
    disp_ioq.accept[1] = 0;
    fpr.ioq_rdata = 0;
    fpr.ioq_rvalid = 1'b1;
    rou_lsu.store = 0;
    rou_lsu.dest = 0;
    rou_lsu.sq_vaddr = 0;
    rou_lsu.pc = 0;
    rou_lsu.second_store = '0;
    rou_lsu.second_dest = '0;
    rou_lsu.second_sq_vaddr = '0;
    rou_lsu.valid = 0;
    rou_cmu.slot = '{default:'0};
    rou_cmu.atomic_sc = 0;
    rou_cmu.fence_time = 0;
    rou_cmu.cbo_inval = 0;
    rou_cmu.cbo_block = '0;
    rou_cmu.flush_pipe = 0;
    pmp_update.addr_we = 0;
    pmp_update.addr_idx = 0;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 0;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.cfg_x = 1;
    pmp_update.cfg_l = 0;
    pmp_update.mode_off = '1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_tor = 0;
    pmp_update.mode_na4 = 0;
    pmp_update.mode_napot = 1;
    l1d_bus.rerr = 0;
    l1d_bus.ptw_rerr = 0;
    l1d_bus.rlast = 1;
    l1d_bus.difftest_skip = 0;
    l1d_bus.wready = 1;
    l1d_bus.werr = 0;
    tick(3);
    reset = 0;
    pmp_update.addr_we = 1;
    pmp_update.cfg_we = 1;
    tick(1);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    csr_bcast.mprv = 1;
    csr_bcast.mpp = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = 'h80001;
    csr_bcast.menvcfg_pbmte = 0;
    cmu_bcast.rob_head = 3;
    for (int i = 0; i < 2; i++) begin
      dispatch[i].uop.execute.memory.load = 1;
      dispatch[i].uop.execute.int_op.alu = `RAPT_ALU_LW__;
      dispatch[i].uop.rd = 5'(10+i);
      dispatch[i].prd = $bits(dispatch[i].prd)'(10+i);
      dispatch[i].dest = $bits(dispatch[i].dest)'(3+i);
    end
    dispatch[0].pr1 = 9;
    dispatch[1].op1 = IoVA;
    disp_ioq.accept[0] = 1;
    disp_ioq.accept[1] = 1;
    tick(1);
    disp_ioq.accept[0] = 0;
    disp_ioq.accept[1] = 0;
    for (int c = 0; c < 20 && !dut.exu_lsu.rvalid; c++) tick(1);
    check(dut.exu_lsu.rvalid && dut.exu_lsu.raddr == IoVA && !dut.exu_lsu.ordered,
          "younger translated load did not own request A");
    producer.valid = 1;
    producer.prd = 9;
    producer.result = RamVA;
    tick(1);
    producer.valid = 0;
    if ($test$plusargs("FLUSH_RETRY")) begin
      for (int c = 0; c < 100 && !lsu_l1d.rretry; c++) tick(1);
      check(lsu_l1d.rretry, "retry/flush collision not reached");
      cmu_bcast.flush_pipe = 1;
      #1;
      check(!lsu_l1d.rretry && !dut.exu_lsu.rretry, "flush did not suppress retry");
      tick(1);
      cmu_bcast.flush_pipe = 0;
      tick(20);
      check(
          commits == 0 && mmio_reads == 0 && !dut.exu_lsu.rvalid
            && dut.u_ioq.ioq_valid == 0 && dut.u_ioq.ioq_needs_ordered == 0,
          "retry/flush collision left a request or completion");
      $display("PASS: translated retry/flush collision XLEN=%0d", XLEN);
      $finish;
    end
    for (int c = 0; c < 150 && commits == 0; c++) tick(1);
    check(commits == 1 && retries == 1 && ram_reads == 1 && mmio_reads == 0,
          "older RAM load did not escape translated MMIO blocking");
    tick(5);
    check(!dut.exu_lsu.rvalid && mmio_reads == 0, "MMIO retried before ROB head");
    if ($test$plusargs("FLUSH_DEFERRED")) begin
      cmu_bcast.flush_pipe = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      cmu_bcast.rob_head = 4;
      tick(20);
      check(
          commits == 1 && mmio_reads == 0 && !dut.exu_lsu.rvalid
            && dut.u_ioq.ioq_valid == 0 && dut.u_ioq.ioq_needs_ordered == 0,
          "flushed deferred MMIO survived recovery");
      $display("PASS: translated deferred-load flush XLEN=%0d", XLEN);
      $finish;
    end
    cmu_bcast.rob_head = 4;
    for (int c = 0; c < 100 && commits != 2; c++) tick(1);
    check(commits == 2 && retries == 1 && mmio_reads == 1,
          "MMIO did not complete exactly once after ordered replay");
    tick(5);
    check(mmio_reads == 1 && commits == 2, "duplicate completion or MMIO read");
    $display("PASS: real IOQ/SQ/L1D translated MMIO replay XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_memory_coherence_progress ----
// Exercise the actual L1D/bus coherence loop, including bus request ownership.
// The LSU-facing load represents an already translated, non-replayable beat.
module tb_memory_coherence_progress #(
    parameter int PostedWrites = 0
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam logic [XLEN-1:0] Base = XLEN'('h80000000);
  localparam logic [XLEN-1:0] LoadAddr = Base + 'h100;
  localparam logic [XLEN-1:0] PteAddr = Base + 'h800;
  logic clock = 0, reset = 1;
  logic coherent_request, coherent_write, coherent_ready;
  logic [`RAPT_XLEN-1:0] coherent_addr;
  logic writeback_drain = 0;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  l1d_bus_if l1d_bus ();
  l1i_bus_if l1i_bus ();
  mem_link_if mem ();

  rapt_l1d #(
      .WriteBack(1),
      .LineRefill(1)
  ) dut (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .coherent_request,
      .coherent_addr,
      .coherent_write,
      .coherent_ready,
      .writeback_drain,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .exu_l1d,
      .l1d_bus,
      .probe_valid_i(1'b0),
      .probe_addr_i('0),
      .probe_release_ready_i(1'b0),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0)
  );
  rapt_bus #(
      .PostedWrites(PostedWrites)
  ) bus_dut (
      .clock,
      .reset,
      .coherent_request,
      .coherent_addr,
      .coherent_write,
      .coherent_ready,
      .cmu_bcast,
      .csr_bcast,
      .l1d_bus,
      .l1i_bus,
      .mem
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  byte unsigned backing[4096];
  int delay_max = 7, seed = 1;
  int unsigned rng;
  int cycle, read_delay, write_delay, ar_delay, aw_delay;
  int read_beats, read_step, read_offset, write_offset;
  logic reading, writing;
  logic [3:0] read_id, write_id;
  logic [XLEN-1:0] write_data;
  logic [Bytes-1:0] write_strb;
  int load_done, store_done, pte_done, data_reads, pte_reads, stores;
  logic [XLEN-1:0] load_value, pte_value, pte_expected;
  logic [XLEN-1:0] store_addr;
  bit issued_first;
  bit strict_order = 1;
  int load_age, store_age, ptw_age;
  int max_load_age = 0, max_store_age = 0, max_ptw_age = 0;
  int scheduled_cases = 0;
  logic [26:0] arrival_coverage = '0;

  function automatic logic [XLEN-1:0] memory_word(input int offset);
    logic [XLEN-1:0] value;
    for (int b = 0; b < Bytes; b++) value[b*8+:8] = backing[offset+b];
    return value;
  endfunction

  // Fair but independently delayed AR, R beats, AW and B. Commit writes only
  // at B so an incorrectly reordered refill observes stale bytes.
  assign mem.rd_req_ready = !reading && ar_delay == 0;
  assign mem.wr_req_ready = !writing && aw_delay == 0;
  assign mem.rd_rsp_valid = reading && read_delay == 0;
  assign mem.rd_rsp_id = read_id;
  assign mem.rd_rsp_data = memory_word(read_offset);
  assign mem.rd_rsp_last = read_beats == 1;
  assign mem.rd_rsp_error = 0;
  assign mem.wr_rsp_valid = writing && write_delay == 0;
  assign mem.wr_rsp_id = write_id;
  assign mem.wr_rsp_error = 0;

  always @(posedge clock) begin
    if (reset) begin
      rng = unsigned'(seed);
      cycle = 0;
      reading = 0;
      writing = 0;
      read_offset = 0;
      read_beats = 0;
      ar_delay = 0;
      aw_delay = 0;
      load_age = 0;
      store_age = 0;
      ptw_age = 0;
      load_done = 0;
      store_done = 0;
      pte_done = 0;
      data_reads = 0;
      pte_reads = 0;
      stores = 0;
    end else begin
      cycle++;
      // Observe each request from presentation, including time before AR.
      // Other requests completing must not reset a starved request's age.
      if (lsu_l1d.rvalid && !lsu_l1d.rready) load_age++;
      else load_age = 0;
      if (lsu_l1d.wvalid && !lsu_l1d.wready) store_age++;
      else store_age = 0;
      if (l1i_bus.arvalid && !l1i_bus.ptw_rvalid) ptw_age++;
      else ptw_age = 0;
      if (load_age > max_load_age) max_load_age = load_age;
      if (store_age > max_store_age) max_store_age = store_age;
      if (ptw_age > max_ptw_age) max_ptw_age = ptw_age;
      check(load_age < 1024 + 128 * delay_max, "load age exceeded bound before completion");
      check(store_age < 1024 + 128 * delay_max, "store age exceeded bound before completion");
      check(ptw_age < 1024 + 128 * delay_max, "PTW age exceeded bound before completion");
      rng = rng * 1664525 + 1013904223;
      if (lsu_l1d.trap) $fatal(1, "unexpected load trap");
      if (lsu_l1d.rvalid && lsu_l1d.rready) begin
        load_done++;
        load_value = lsu_l1d.rdata;
      end
      if (lsu_l1d.wvalid && lsu_l1d.wready) store_done++;
      if (l1i_bus.ptw_rvalid) begin
        check(!l1i_bus.ptw_rerr, "unexpected PTW error");
        pte_done++;
        pte_value = l1i_bus.rdata;
        pte_expected = memory_word('h800);
      end
      if (mem.rd_req_valid && mem.rd_req_ready) begin
        check(mem.rd_req_addr >= Base && mem.rd_req_addr < Base + 4096, "read outside test memory");
        if (mem.rd_req_id == 3) begin
          pte_reads++;
          check(mem.rd_req_addr == PteAddr, "PTW read address corrupted");
          if (strict_order) check(load_done != 0, "PTW overtook active data load");
          if (strict_order && issued_first) check(store_done != 0, "PTW overtook owned store");
        end else begin
          data_reads++;
          if (strict_order && issued_first) check(store_done != 0, "refill overtook owned store B");
        end
        reading <= 1;
        read_id <= mem.rd_req_id;
        read_offset <= int'(mem.rd_req_addr - Base);
        read_beats <= int'(mem.rd_req_len) + 1;
        read_step <= 1 << mem.rd_req_size;
        read_delay <= int'(rng % unsigned'(delay_max + 1));
      end else if (mem.rd_rsp_valid && mem.rd_rsp_ready) begin
        read_beats <= read_beats - 1;
        read_offset <= read_offset + read_step;
        read_delay <= int'((rng >> 8) % unsigned'(delay_max + 1));
        if (read_beats == 1) reading <= 0;
      end else if (reading && read_delay > 0) read_delay <= read_delay - 1;
      if (mem.wr_req_valid && mem.wr_req_ready) begin
        check(mem.wr_req_addr == store_addr, "unexpected write address");
        check(!mem.wr_req_zero, "unexpected zero burst");
        stores++;
        if (strict_order && !issued_first) check(pte_done != 0, "new store escaped PTW coherence");
        writing <= 1;
        write_id <= mem.wr_req_id;
        write_offset <= int'(mem.wr_req_addr - Base) & ~(Bytes-1);
        write_data <= mem.wr_req_data;
        write_strb <= mem.wr_req_strb;
        // Keep an owned write outstanding while load and PTW collide.
        write_delay <= delay_max + 16;
      end else if (mem.wr_rsp_valid && mem.wr_rsp_ready) begin
        for (int b = 0; b < Bytes; b++)
        if (write_strb[b]) backing[write_offset+b] <= write_data[b*8+:8];
        writing <= 0;
      end else if (writing && write_delay > 0) write_delay <= write_delay - 1;
      if (ar_delay == 0) ar_delay <= int'((rng >> 16) % unsigned'(delay_max + 1));
      else ar_delay <= ar_delay - 1;
      if (aw_delay == 0) aw_delay <= int'((rng >> 4) % unsigned'(delay_max + 1));
      else aw_delay <= aw_delay - 1;
    end
  end

  task automatic drive_store;
    lsu_l1d.waddr = store_addr;
    lsu_l1d.walu = 8'h03;
    lsu_l1d.wdata = XLEN'('habdd);
    lsu_l1d.wvalid = 1;
  endtask

  task automatic run_collision(input bit first, input int relation, input int kind);
    int bound;
    bit same_line;
    logic [XLEN-1:0] expected_load, expected_pte, expected_store;
    @(negedge clock);
    reset = 1;
    init_l1d_inputs();
    l1i_bus.arvalid = 0;
    l1i_bus.arburst = 0;
    l1i_bus.ar_ptw = 1;
    l1i_bus.araddr = PteAddr;
    l1i_bus.noallocate = 0;
    l1i_bus.rpbmt = 0;
    issued_first = first;
    same_line = relation == 1;
    store_addr = same_line ? LoadAddr + XLEN'(Bytes) : relation == 2 ? PteAddr : Base + 'h418;
    for (int b = 0; b < 4096; b++) backing[b] = 8'(b ^ (b >> 4) ^ 'h5a);
    expected_load = memory_word('h100);
    expected_pte = memory_word('h800);
    expected_store = memory_word(int'(store_addr - Base));
    expected_store[15:0] = 16'habdd;
    if (first && relation == 2) expected_pte = expected_store;
    tick(5);
    @(negedge clock);
    reset = 0;
    tick(3);
    if (first) begin
      @(negedge clock);
      drive_store();
      tick(1);
      check(dut.lsu_bus_write_pending_q, "failed to establish owned store");
    end
    @(negedge clock);
    lsu_l1d.raddr = LoadAddr;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    lsu_l1d.rmisaligned = (kind == 1);
    lsu_l1d.atomic_lock = (kind == 2);
    lsu_l1d.rcheck_valid = (kind == 1);
    lsu_l1d.rcheck_size_m1 = 0;
    lsu_l1d.rorig_size_m1 = 1;
    l1i_bus.arvalid = 1;
    tick(1);
    @(negedge clock);
    if (!first) drive_store();
    #1;
    check(coherent_request, "collision did not request coherence");
    check(!coherent_ready, "collision did not wait for L1D");
    // All delays are bounded. A timeout is a progress failure, not a slow bus.
    bound = 1024 + 128 * delay_max;
    for (int n = 0; n < bound; n++) begin
      @(negedge clock);
      if (load_done != 0) lsu_l1d.rvalid = 0;
      if (store_done != 0) lsu_l1d.wvalid = 0;
      if (pte_done != 0) l1i_bus.arvalid = 0;
      if (load_done != 0 && store_done != 0 && pte_done != 0) break;
    end
    check(load_done == 1 && store_done == 1 && pte_done == 1, $sformatf(
          "progress timeout first=%0d relation=%0d kind=%0d load/store/ptw=%0d/%0d/%0d state=%0d",
          first,
          relation,
          kind,
          load_done,
          store_done,
          pte_done,
          dut.l1d_state
          ));
    check(load_value == expected_load, "load data corrupted");
    check(pte_value == expected_pte, "PTW data corrupted");
    check(data_reads == 1 && pte_reads == 1, "missing or duplicate read transaction");
    check(stores == (same_line && !first ? 0 : 1), "missing or duplicate store transaction");
    tick(4);
    // Read the stored word back through the cache; same-line cases also catch
    // a late refill overwriting the local partial store's bytes.
    @(negedge clock);
    load_done = 0;
    lsu_l1d.raddr = store_addr;
    lsu_l1d.rmisaligned = 0;
    lsu_l1d.atomic_lock = 0;
    lsu_l1d.rcheck_valid = 0;
    lsu_l1d.rvalid = 1;
    for (int n = 0; n < bound && load_done == 0; n++) @(negedge clock);
    lsu_l1d.rvalid = 0;
    check(load_done == 1 && load_value == expected_store,
          "partial store or adjacent bytes lost after refill");
    $display("case PASS first=%0d relation=%0d kind=%0d cycles=%0d", first, relation, kind, cycle);
  endtask


  // Explore all 27 relative start schedules, including ties and both sides
  // arriving while the other already owns a transaction. Data checks remain
  // enabled; only the fixed collision's deliberately stronger ordering checks
  // are disabled because an early PTW may legally precede the load.
  task automatic run_schedule(input int ld_start, input int st_start, input int ip_start,
                              input int relation, input int kind);
    int bound;
    logic [XLEN-1:0] expected_load, expected_store;
    @(negedge clock);
    reset = 1;
    strict_order = 0;
    init_l1d_inputs();
    l1i_bus.arvalid = 0;
    l1i_bus.arburst = 0;
    l1i_bus.ar_ptw = 1;
    l1i_bus.araddr = PteAddr;
    l1i_bus.noallocate = 0;
    l1i_bus.rpbmt = 0;
    store_addr = relation == 1 ? LoadAddr + XLEN'(Bytes) : relation == 2 ? PteAddr : Base + 'h418;
    for (int b = 0; b < 4096; b++) backing[b] = 8'(b ^ (b >> 4) ^ 'h5a);
    expected_load = memory_word('h100);
    expected_store = memory_word(int'(store_addr - Base));
    expected_store[15:0] = 16'habdd;
    tick(5);
    @(negedge clock);
    reset = 0;
    lsu_l1d.raddr = LoadAddr;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rmisaligned = kind == 1;
    lsu_l1d.atomic_lock = kind == 2;
    lsu_l1d.rcheck_valid = kind == 1;
    lsu_l1d.rorig_size_m1 = 1;
    drive_store();
    lsu_l1d.wvalid = 0;
    bound = 1024 + 128 * delay_max;
    for (int step = 0; step < bound; step++) begin
      lsu_l1d.rvalid = step >= ld_start && load_done == 0;
      lsu_l1d.wvalid = step >= st_start && store_done == 0;
      l1i_bus.arvalid = step >= ip_start && pte_done == 0;
      if (load_done != 0 && store_done != 0 && pte_done != 0) break;
      @(negedge clock);
    end
    check(load_done == 1 && store_done == 1 && pte_done == 1, $sformatf(
          "schedule timeout ld/st/ip=%0d/%0d/%0d relation=%0d kind=%0d",
          ld_start,
          st_start,
          ip_start,
          relation,
          kind
          ));
    check(load_value == expected_load, "scheduled load data corrupted");
    // Coherence permits the old or new PTE according to actual write order.
    // The responder records the expected PTE at the returned beat below.
    check(pte_value == pte_expected, "scheduled PTW returned stale or misrouted data");
    check(data_reads == 1 && pte_reads == 1 && stores <= 1,
          "scheduled traffic lost/duplicated a transaction");
    tick(4);
    @(negedge clock);
    load_done = 0;
    lsu_l1d.raddr = store_addr;
    lsu_l1d.rmisaligned = 0;
    lsu_l1d.atomic_lock = 0;
    lsu_l1d.rcheck_valid = 0;
    lsu_l1d.rvalid = 1;
    for (int n = 0; n < bound && load_done == 0; n++) @(negedge clock);
    lsu_l1d.rvalid = 0;
    check(load_done == 1 && load_value == expected_store,
          "scheduled partial store or adjacent bytes lost");
    arrival_coverage[ld_start*9+st_start*3+ip_start] = 1;
    scheduled_cases++;
  endtask

  // All dirty requests may already have issued while the WB buffer still
  // owns their B responses. A younger SQ store must not claim that response.
  task automatic run_buffered_owner;
    @(negedge clock);
    reset = 1;
    strict_order = 0;
    init_l1d_inputs();
    l1i_bus.arvalid = 0;
    store_addr = Base;
    tick(5);
    @(negedge clock);
    reset = 0;
    drive_store();
    lsu_l1d.walu = XLEN == 64 ? 8'hff : 8'h0f;
    for (int n = 0; n < 100 && store_done == 0; n++) @(negedge clock);
    check(store_done == 1 && stores == 0, "full store did not dirty local cache");
    lsu_l1d.wvalid = 0;
    tick(4);
    writeback_drain = 1;
    for (int n = 0; n < 2048 && stores == 0; n++) @(negedge clock);
    check(stores == 1 && dut.wb_busy, "dirty writeback did not issue");
    writeback_drain = 0;
    // Extend only this response to expose the all-issued/awaiting-B interval.
    write_delay = 100;
    for (int n = 0; n < 50 && dut.wb_state != dut.WB_IDLE; n++) @(negedge clock);
    check(dut.wb_state == dut.WB_IDLE && dut.wb_busy && !dut.wb_valid,
          "did not expose all-issued pending writeback");
    check(!coherent_ready && !dut.writeback_idle, "pending B released coherence/drain");
    store_addr = Base + 'h418;
    drive_store();
    while (writing) begin
      #1;
      check(!l1d_bus.awvalid && !dut.lsu_bus_write_pending_q,
            "younger SQ store claimed outstanding WB owner");
      check(store_done == 1, "WB response acknowledged younger SQ store");
      @(negedge clock);
    end
    for (int n = 0; n < 256 && store_done == 1; n++) @(negedge clock);
    lsu_l1d.wvalid = 0;
    check(store_done == 2 && stores == 2, "younger SQ store lost its own response");
    $display("case PASS buffered writeback response ownership");
  endtask

  initial begin
    if ($value$plusargs("SEED=%d", seed)) begin
    end
    if ($value$plusargs("BUS_DELAY_MAX=%d", delay_max)) begin
    end
    check(delay_max >= 0 && delay_max <= 255, "BUS_DELAY_MAX must be 0..255");
    for (int first = 0; first < 2; first++)
    for (int relation = 0; relation < 3; relation++)
    for (int kind = 0; kind < 3; kind++) run_collision(1'(first), relation, kind);
    for (int ld_start = 0; ld_start < 3; ld_start++)
    for (int st_start = 0; st_start < 3; st_start++)
    for (int ip_start = 0; ip_start < 3; ip_start++)
    for (int relation = 0; relation < 3; relation++)
    for (int kind = 0; kind < 3; kind++) run_schedule(ld_start, st_start, ip_start, relation, kind);
    if (PostedWrites > 0) run_buffered_owner();
    check(&arrival_coverage && scheduled_cases == 243, "arrival schedule coverage incomplete");
    $display("PASS: 243 schedules, request max ages load/store/PTW=%0d/%0d/%0d", max_load_age,
             max_store_age, max_ptw_age);
    $display("PASS: L1D/bus coherence progress XLEN=%0d seed=%0d delay=%0d", XLEN, seed, delay_max);
    $finish;
  end
endmodule

// ---- tb_memory_drain ----
module tb_memory_drain;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  logic request_i = 0, stores_empty_i = 1, memory_idle_i = 1, writeback_idle_i = 1;
  wire drain_o, done_o;
  rapt_memory_drain dut (.*);
  int completed = 0, cancelled = 0;
  task automatic tick;
    @(posedge clock);
    #1;
  endtask
  task automatic expect_phase(input bit drain, done);
    assert (drain_o == drain && done_o == done)
    else $fatal(1, "drain protocol got=%b%b expected=%b%b", drain_o, done_o, drain, done);
  endtask
  task automatic release_request;
    request_i = 0;
    tick();
    expect_phase(0, 0);
  endtask
  initial begin
    repeat (2) tick();
    reset = 0;
    tick();
    expect_phase(0, 0);
    // An already quiet memory cannot acknowledge combinationally. A request
    // must first enter the active drain phase and then observe quiescence.
    request_i = 1;
    #1;
    expect_phase(0, 0);
    tick();
    expect_phase(1, 0);
    tick();
    expect_phase(0, 1);
    completed++;
    // Completion belongs to this transaction. Subsequent external activity
    // cannot withdraw it while the owner waits to retire.
    stores_empty_i = 0;
    memory_idle_i = 0;
    writeback_idle_i = 0;
    repeat (4) begin
      tick();
      expect_phase(0, 1);
    end
    release_request();
    // Independently delay the last older SQ store, a late refill installation,
    // and dirty/posted-write completion. Every condition must be satisfied.
    for (int delayed = 0; delayed < 3; delayed++) begin
      stores_empty_i = delayed != 0;
      memory_idle_i = delayed != 1;
      writeback_idle_i = delayed != 2;
      request_i = 1;
      repeat (8) begin
        tick();
        expect_phase(1, 0);
      end
      stores_empty_i = 1;
      memory_idle_i = 1;
      writeback_idle_i = 1;
      #1;
      expect_phase(1, 0);
      tick();
      expect_phase(0, 1);
      completed++;
      release_request();
    end
    // Cancellation wins over a coincident idle observation, and a retry owns
    // a fresh transaction rather than inheriting the discarded completion.
    for (int iteration = 0; iteration < 100; iteration++) begin
      memory_idle_i = 0;
      request_i = 1;
      tick();
      expect_phase(1, 0);
      memory_idle_i = 1;
      release_request();
      cancelled++;
      request_i = 1;
      tick();
      expect_phase(1, 0);
      tick();
      expect_phase(0, 1);
      completed++;
      release_request();
    end
    request_i = 1;
    tick();
    expect_phase(1, 0);
    reset = 1;
    tick();
    expect_phase(0, 0);
    reset = 0;
    tick();
    expect_phase(1, 0);
    tick();
    expect_phase(0, 1);
    reset = 1;
    tick();
    expect_phase(0, 0);
    $display("PASS: drain request/completion completed=%0d cancelled=%0d", completed, cancelled);
    $finish;
  end
endmodule
