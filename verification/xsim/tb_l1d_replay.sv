`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// ---- tb_l1d_store_pbmt ----
module tb_l1d_store_pbmt;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] Addr = 'h80000000;
  localparam logic [4:0] LoadAlu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
  logic clock = 0, reset = 1;
  `include "tb_l1d_harness.svh"
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"
  logic [XLEN-1:0] backing;
  int read_delay, reads, writes;
  assign l1d_bus.rready = l1d_bus.arvalid && read_delay == 0;
  always_ff @(posedge clock) begin
    if (reset) begin
      backing <= 'h11223344;
      reads <= 0;
      writes <= 0;
      read_delay <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        reads <= reads + 1;
        read_delay <= 3;
      end else if (read_delay > 0) begin
        read_delay <= read_delay - 1;
        if (read_delay == 1) begin
          l1d_bus.rdata <= backing;
          l1d_bus.rvalid <= 1;
        end
      end
      if (l1d_bus.wvalid && l1d_bus.wready) begin
        writes <= writes + 1;
        for (int b = 0; b < XLEN / 8; b++)
        if (l1d_bus.wstrb[b]) backing[b*8+:8] <= l1d_bus.wdata[b*8+:8];
      end
    end
  end
  task automatic read_value(input logic [XLEN-1:0] value);
    lsu_l1d.raddr = Addr;
    lsu_l1d.ralu = LoadAlu;
    lsu_l1d.rvalid = 1;
    for (int cycle = 0; cycle < 200; cycle++) begin
      #1;
      if (lsu_l1d.rready) begin
        check(!lsu_l1d.trap && lsu_l1d.rdata == value, "backing-memory read mismatch");
        tick(1);
        lsu_l1d.rvalid = 0;
        tick(4);
        return;
      end
      tick(1);
    end
    fail("read timeout");
  endtask
  initial begin
    for (int attr = 1; attr <= 2; attr++) begin
      for (int hot = 0; hot < 2; hot++) begin
        for (int partial = 0; partial < 2; partial++) begin
          reset = 1;
          init_l1d_inputs();
          tick(4);
          reset = 0;
          tick(3);
          if (hot != 0) read_value('h11223344);
          lsu_l1d.waddr = Addr;
          lsu_l1d.wpbmt = 2'(attr);
          lsu_l1d.walu = partial != 0 ? 8'h1 : (XLEN == 64 ? 8'hff : 8'h0f);
          lsu_l1d.wzero = 0;
          lsu_l1d.wdata = 'h55667788;
          lsu_l1d.wvalid = 1;
          #1;
          check(!lsu_l1d.wready && l1d_bus.wvalid, "typed store failed write-through offer");
          tick(1);
          check(lsu_l1d.wready && !l1d_bus.wvalid, "typed store response was lost or repeated");
          tick(1);
          lsu_l1d.wvalid = 0;
          for (int c = 0; c < 4; c++) begin
            check(!dut.l1d_update, "NC/IO store allocated or updated cache");
            tick(1);
          end
          check(writes == 1, "typed store did not reach backing memory exactly once");
          if (hot != 0) begin
            // Returning to cacheable access requires CBO maintenance, not SFENCE.
            // This test only warmed a clean line; no dirty writeback is needed.
            check(!dut.dirty_any, "PBMT alias maintenance unexpectedly found dirty data");
            cmu_bcast.cbo_block = Addr[XLEN-1:6];
            cmu_bcast.cbo_inval = 1;
            tick(1);
            cmu_bcast.cbo_inval = 0;
            tick(100);
          end
          begin
            automatic int before_reads = reads;
            read_value(partial != 0 ? 'h11223388 : 'h55667788);
            check(reads > before_reads, "typed write was incorrectly cached");
          end
        end
      end
    end
    $display("PASS: NC/IO full/partial writes bypass cold/hot L1D and preserve backing data");
    $finish;
  end
endmodule

// ---- tb_l1d_trap_owner ----
module tb_l1d_trap_owner;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] VA = 'h40000120;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic accept_walk;
    for (int n = 0; n < 50 && !l1d_bus.arvalid; n++) tick(1);
    check(l1d_bus.arvalid && l1d_bus.ar_ptw, "expected page-table request");
    l1d_bus.rready = 1;
    tick(1);
    l1d_bus.rready = 0;
  endtask

  task automatic run_case(input bit store_fault, input bit same_address);
    logic [XLEN-1:0] other_va, expected_pa;
    other_va=VA+(same_address ? XLEN'(0) : XLEN'('h2000));
    expected_pa=other_va+XLEN'('h40000000);
    reset=1;
    init_l1d_inputs();
    lsu_l1d.rvalid_b=0;
    l1d_bus.rready=0;
    tick(3);
    reset = 0;
    tick(1);
    pmp_update.addr_we=1;
    pmp_update.raw_addr='1;
    pmp_update.napot_mask='1;
    pmp_update.cfg_we[0]=1;
    pmp_update.mode_off[0]=0;
    pmp_update.mode_napot[0]=1;
    pmp_update.cfg_r[0]=1;
    pmp_update.cfg_w[0]=1;
    pmp_update.cfg_x[0]=1;
    tick(1);
    pmp_update.addr_we=0;
    pmp_update.cfg_we=0;
    csr_bcast.priv=`RAPT_PRIV_S;
    csr_bcast.dmmu_en=1;
    csr_bcast.satp_ppn='h80001;
    lsu_l1d.raddr=store_fault ? other_va : VA;
    lsu_l1d.ralu=`RAPT_ALU_LW__;
    exu_l1d.vaddr=store_fault ? VA : other_va;
    exu_l1d.mmu_en=1;
    exu_l1d.walu=`RAPT_SW_WSTRB;
    lsu_l1d.rvalid=!store_fault;
    exu_l1d.valid=store_fault;
    accept_walk();
    // The other port arrives after this walk has acquired its owner.
    // An invalid root PTE faults only the original request.
    lsu_l1d.rvalid=1;
    exu_l1d.valid=1;
    l1d_bus.rdata='0;
    l1d_bus.ptw_rvalid=1;
    tick(1);
    l1d_bus.ptw_rvalid = 0;
    for (int n = 0; n < 10 && !(store_fault ? exu_l1d.trap : lsu_l1d.trap); n++) tick(1);
    #1;
    if (store_fault) begin
      check(exu_l1d.ready && exu_l1d.trap && exu_l1d.cause == 15, "store lost its page fault");
      check(!lsu_l1d.rready && !lsu_l1d.trap, "store fault completed unrelated load");
      exu_l1d.valid = 0;
    end else begin
      check(lsu_l1d.rready && lsu_l1d.trap && lsu_l1d.cause == 13, "load lost its page fault");
      check(!exu_l1d.ready && !exu_l1d.trap, "load fault completed unrelated store translation");
      lsu_l1d.rvalid = 0;
    end
    tick(1);
    // Without reset or flush, the waiting request must obtain its own PA.
    accept_walk();
    l1d_bus.rdata=XLEN'('h200000cf);
    l1d_bus.ptw_rvalid=1;
    tick(1);
    l1d_bus.ptw_rvalid = 0;
    if (store_fault) begin
      for (int n = 0; n < 50 && !l1d_bus.arvalid; n++) tick(1);
      check(l1d_bus.arvalid && !l1d_bus.ar_ptw && l1d_bus.araddr == expected_pa,
            "waiting load did not obtain its own translation");
      l1d_bus.rready = 1;
      tick(1);
      l1d_bus.rready=0;
      l1d_bus.rdata=XLEN'('h12345678);
      l1d_bus.rvalid=1;
      #1;
      check(lsu_l1d.rready && !lsu_l1d.trap && lsu_l1d.rdata == 'h12345678,
            "waiting load failed after other port's trap");
      tick(1);
      l1d_bus.rvalid=0;
      lsu_l1d.rvalid=0;
    end else begin
      for (int n = 0; n < 10 && !exu_l1d.ready; n++) tick(1);
      check(exu_l1d.ready && !exu_l1d.trap && exu_l1d.paddr == expected_pa,
            "waiting store captured stale translation");
      exu_l1d.valid = 0;
    end
    tick(3);
  endtask

  initial begin
    for (int store_fault = 0; store_fault < 2; store_fault++)
    for (int same_address = 0; same_address < 2; same_address++)
    run_case(1'(store_fault), 1'(same_address));
    $display("PASS: L1D trap ownership, concurrent ports and fresh translation XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l1d_write_error ----
module tb_l1d_write_error;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] Addr = 'h80000000, Before = 'h11223344, After = 'h66778899;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  rapt_l1d #(
      // This case checks precise B errors on synchronous write-through stores.
      // Dirty write-back errors have a separate fail-stop regression.
      .WriteBack(1'b0),
      .LineRefill(0)
  ) dut (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_error(),
      .writeback_idle(),
      .writeback_drain(1'b0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .writeback_cbo_done(),
      .coherent_addr('0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .*
  );
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic memory_read(input logic [XLEN-1:0] value);
    lsu_l1d.raddr=Addr;
    lsu_l1d.ralu=`RAPT_ALU_LW__;
    lsu_l1d.rvalid=1;
    for (int n = 0; n < 40; n++) begin
      #1;
      check(!lsu_l1d.rready, "failed store left a cached copy");
      if (l1d_bus.arvalid) break;
      tick(1);
    end
    check(l1d_bus.arvalid && l1d_bus.araddr == Addr, "read miss did not issue");
    l1d_bus.rready = 1;
    tick(1);
    l1d_bus.rready=0;
    l1d_bus.rdata=value;
    l1d_bus.rvalid=1;
    #1;
    check(lsu_l1d.rready && !lsu_l1d.trap && lsu_l1d.rdata == value, "refill returned wrong data");
    tick(1);
    l1d_bus.rvalid=0;
    lsu_l1d.rvalid=0;
    tick(3);
  endtask

  initial begin
    for (int attr = 0; attr < 3; attr++)
    for (int hot = 0; hot < 2; hot++)
    for (int partial = 0; partial < 2; partial++) begin
      reset = 1;
      init_l1d_inputs();
      lsu_l1d.rvalid_b=0;
      l1d_bus.rready=0;
      l1d_bus.wready=0;
      tick(3);
      reset = 0;
      tick(3);
      if (hot) memory_read(Before);
      lsu_l1d.waddr=Addr;
      lsu_l1d.wdata='hdeadbeef;
      lsu_l1d.wpbmt=2'(attr);
      lsu_l1d.walu=partial ? 8'h01 : (XLEN==64 ? 8'hff : 8'h0f);
      lsu_l1d.wzero = 0;
      lsu_l1d.wvalid=1;
      // Error without B completion must not consume or mutate the write.
      l1d_bus.werr=1;
      tick(3);
      check(!lsu_l1d.wready && !lsu_l1d.werr, "stray write error consumed");
      l1d_bus.wready = 1;
      #1;
      check(!lsu_l1d.wready, "write response bypassed its boundary register");
      tick(1);
      l1d_bus.wready=0;
      l1d_bus.werr=0;
      check(lsu_l1d.wready && lsu_l1d.werr, "write failure was not exposed to SQ");
      check(!l1d_bus.wvalid, "registered acknowledgement repeated the failed write");
      tick(1);
      lsu_l1d.wvalid=0;
      l1d_bus.wready=0;
      l1d_bus.werr=0;
      tick(3);
      // Slave may have partially modified memory before returning error.
      // Neither the pre-write value nor intended write value is trustworthy.
      memory_read(After);
      check(!lsu_l1d.trap && !exu_l1d.trap, "posted store error became a young load/store trap");
    end
    $display("PASS: failed writes expose error and invalidate hot/cold PMA/NC/IO copies");
    $finish;
  end
endmodule

// Exercise response ownership across a newly requested victim scan and
// an array refill. Uses the production L1D and bus with held responses.

// Real D-side walker and I-side bus owner share delayed backing memory.
// Writes become visible only on B; unrelated dirty data must remain private.

// ---- tb_cbo_refill_order ----

// Exercise the memory wrapper's precommit CBO owner against an older AXI
// refill. Cleaning an empty tag before RLAST would let its late fill survive.
module tb_cbo_refill_order;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam logic [XLEN-1:0] Target = XLEN'('h80000000);
  localparam logic [XLEN-1:0] Other = Target + 'h1000;
  localparam logic [XLEN-1:0] OrderedTarget = Target + 'h200;
  localparam logic [XLEN-1:0] Device = XLEN'('h10000000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  ifu_l1i_if ifu_l1i ();
  l2_client_if l2_client ();
  axi4_if io_master ();
  logic writeback_drain_i = 0, writeback_cbo_i = 0;
  logic stores_empty_i = 1;
  bit ordered_fence_done = 0;
  logic writeback_done_o, writeback_error_o;
  rapt_memory #(
      .L1dWriteBack(1)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .ifetch_io_authorized_i(1'b0),
      .ifetch_io_start_o(),
      .ifetch_io_owner_pc_o(),
      .data_idle_o(),
      .writeback_idle_o(),
      .writeback_clean_i(1'b0),
      .writeback_cbo_invalidate_i(1'b1),
      .writeback_block_i(Target[XLEN-1:6]),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      .*
  );
  rapt_l2_subsystem l2_subsystem (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .client(l2_client),
      .io_master
  );
  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  logic reading = 0, hold_read = 1;
  logic [XLEN-1:0] read_addr;
  logic [3:0] read_id;
  int beats_left, read_step, reads = 0;
  // A clean invalidation can miss in L1D and refill from the resident L2
  // line. Count accepted L1D requests at the cache boundary in both cases.
  int l1d_reads = 0;
  function automatic logic [XLEN-1:0] memory_word(input logic [XLEN-1:0] addr);
    return addr ^ XLEN'('h12345678);
  endfunction
  assign io_master.arready = !reading;
  assign io_master.rvalid = reading && !hold_read;
  assign io_master.rid = read_id;
  assign io_master.rdata = memory_word(read_addr);
  assign io_master.rresp = 0;
  assign io_master.rlast = beats_left == 1;
  assign io_master.awready = 1;
  assign io_master.wready = 1;
  assign io_master.bvalid = 0;
  assign io_master.bid = 0;
  assign io_master.bresp = 0;
  always @(posedge clock) begin
    if (reset) begin
      reading <= 0;
      reads = 0;
      l1d_reads = 0;
    end else begin
      if (dut.l1d_bus.arvalid && dut.l1d_bus.rready) l1d_reads++;
      if (io_master.arvalid && io_master.arready) begin
        if (!(io_master.araddr inside {Target, OrderedTarget, Device}))
          $fatal(1, "unexpected read %h", io_master.araddr);
        if (io_master.araddr == Device && !ordered_fence_done)
          $fatal(1, "device read overtook ordinary fence completion");
        reading <= 1;
        read_addr <= io_master.araddr;
        read_id <= io_master.arid;
        read_step <= 1 << io_master.arsize;
        beats_left <= int'(io_master.arlen) + 1;
        reads++;
      end else if (io_master.rvalid && io_master.rready) begin
        beats_left <= beats_left - 1;
        read_addr <= read_addr + XLEN'(read_step);
        if (beats_left == 1) reading <= 0;
      end
      if (io_master.awvalid || io_master.wvalid) $fatal(1, "CBO swept unrelated dirty cache line");
      if (writeback_error_o) $fatal(1, "unexpected writeback error");
    end
  end

  task automatic begin_load(input logic [XLEN-1:0] addr);
    @(negedge clock);
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr = addr;
    lsu_l1d.ralu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
  endtask
  task automatic finish_load(input logic [XLEN-1:0] expected);
    for (int n = 0; n < 10000; n++) begin
      @(posedge clock);
      if (lsu_l1d.rready) begin
        if (lsu_l1d.trap || lsu_l1d.rdata != expected)
          $fatal(1, "load expected=%h got=%h trap=%b", expected, lsu_l1d.rdata, lsu_l1d.trap);
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        return;
      end
    end
    $fatal(1, "load timeout");
  endtask
  initial begin
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    ifu_l1i.pc = 0;
    ifu_l1i.invalid = 1;
    ifu_l1i.consumed = 0;
    ifu_l1i.cancel = 0;
    ifu_l1i.prefetch_pc = 0;
    ifu_l1i.prefetch_valid = 0;
    repeat (5) @(negedge clock);
    reset = 0;
    @(negedge clock);
    lsu_l1d.waddr = Other;
    lsu_l1d.wdata = XLEN'('h13579bdf);
    lsu_l1d.walu = 8'({Bytes{1'b1}});
    lsu_l1d.wvalid = 1;
    for (int n = 0; n < 10000; n++) begin
      @(posedge clock);
      if (lsu_l1d.wready) break;
    end
    if (!lsu_l1d.wready) $fatal(1, "sentinel store timeout");
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    repeat (5) @(negedge clock);

    // Ordinary fences drain SQ and outstanding memory while preserving
    // dirty resident data. Neither condition may be mistaken for completion.
    stores_empty_i = 0;
    writeback_drain_i = 1;
    repeat (10) begin
      @(negedge clock);
      if (writeback_done_o) $fatal(1, "ordinary fence ignored nonempty SQ");
    end
    begin_load(OrderedTarget);
    for (int n = 0; n < 10000 && !reading; n++) @(negedge clock);
    if (!reading) $fatal(1, "ordered refill did not reach AXI");
    stores_empty_i = 1;
    repeat (10) begin
      @(negedge clock);
      if (writeback_done_o) $fatal(1, "ordinary fence ignored outstanding memory");
    end
    hold_read = 0;
    finish_load(memory_word(OrderedTarget));
    for (int n = 0; n < 10000 && !writeback_done_o; n++) @(negedge clock);
    if (!writeback_done_o) $fatal(1, "ordinary fence failed to finish");
    ordered_fence_done = 1;
    writeback_drain_i = 0;
    repeat (10) @(negedge clock);
    begin_load(Device);
    finish_load(memory_word(Device));
    repeat (10) @(negedge clock);
    begin_load(Other);
    finish_load(XLEN'('h13579bdf));
    if (reads != 2 || l1d_reads != 2)
      $fatal(1, "ordinary fence swept or invalidated dirty sentinel");
    $display("PASS: RV%0d ordinary fence waits SQ/memory and orders device read without sweep",
             XLEN);

    hold_read = 1;
    begin_load(Target);
    for (int n = 0; n < 10000 && !reading; n++) @(negedge clock);
    if (!reading) $fatal(1, "refill did not reach AXI");
    writeback_cbo_i = 1;
    writeback_drain_i = 1;
    repeat (20) begin
      @(negedge clock);
      if (dut.cache_cbo_active_q || writeback_done_o)
        $fatal(1, "CBO armed before older refill completed");
    end
    hold_read = 0;
    finish_load(memory_word(Target));
    for (int n = 0; n < 10000 && !writeback_done_o; n++) @(negedge clock);
    if (!writeback_done_o) $fatal(1, "CBO did not finish after RLAST");
    writeback_drain_i = 0;
    writeback_cbo_i = 0;
    repeat (10) @(negedge clock);
    begin_load(Target);
    finish_load(memory_word(Target));
    if (l1d_reads != 4 || (!rapt_pkg::L2LinkConfig.cache && reads != 4))
      $fatal(1, "late refill survived CBO invalidation");
    repeat (20) @(negedge clock);
    begin_load(Other);
    finish_load(XLEN'('h13579bdf));
    if (l1d_reads != 4) $fatal(1, "CBO invalidated unrelated same-set line");
    $display("PASS: RV%0d precommit CBO waits for older refill and prevents late resurrection",
             XLEN);
    $finish;
  end
  initial begin
    #10000000;
    $fatal(1, "CBO refill order timeout");
  end
endmodule

module tb_l1d_mmio_retry_wb;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam logic [XLEN-1:0] Base = XLEN'('h80000000);
  localparam logic [XLEN-1:0] Other = Base + 'h9080;
  localparam logic [XLEN-1:0] Target = Base + 'h2080;
  localparam logic [XLEN-1:0] Va = XLEN'('h40000000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  l1d_bus_if l1d_bus ();
  l1i_bus_if l1i_bus ();
  mem_link_if mem ();
  logic coherent_request, coherent_write, coherent_ready;
  logic [XLEN-1:0] coherent_addr;
  logic writeback_error, writeback_idle;
  logic writeback_drain = 0;
  logic writeback_cbo = 0, writeback_cbo_invalidate = 0, writeback_cbo_done;
  logic [XLEN-1:6] writeback_block = 0;
  rapt_pkg::l2tlb_req_t l2tlb_req[2];
  rapt_pkg::l2tlb_rsp_t l2tlb_rsp[2];
  logic [1:0] l2tlb_ready;
  assign l2tlb_req[0] = '0;
  if (`RAPT_L2TLB_ENTRIES > 0) begin : g_l2tlb
    rapt_l2tlb #(
        .Entries(`RAPT_L2TLB_ENTRIES),
        .XLEN(XLEN)
    ) u_l2tlb (
        .sram_ctrl_i(rapt_pkg::SramCtrlReset),
        .clock(clock),
        .reset(reset),
        .flush(cmu_bcast.fence_time),
        .req_i(l2tlb_req),
        .ready_o(l2tlb_ready),
        .rsp_o(l2tlb_rsp),
        .cancel(1'b0),
        .sfence_valid(1'b0),
        .sfence_vpn('0),
        .sfence_asid('0),
        .sfence_all_vpn(1'b1),
        .sfence_all_asid(1'b1)
    );
  end else begin : g_no_l2tlb
    assign l2tlb_ready = '0;
    assign l2tlb_rsp[0] = '0;
    assign l2tlb_rsp[1] = '0;
  end
  rapt_l1d #(
      .WriteBack(1),
      .TargetedCoherence(0),
      .DirtySkip(1'b0),
      .L2Tlb(`RAPT_L2TLB_ENTRIES > 0)
  ) dut (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(l2tlb_req[1]),
      .l2tlb_ready_i(l2tlb_ready[1]),
      .l2tlb_rsp_i(l2tlb_rsp[1]),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .*
  );
  rapt_bus bus_dut (
      .rd_req_cacheable(),
      .*
  );
  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  byte unsigned backing[131072];
  logic reading = 0, writing = 0;
  logic [3:0] read_id, write_id;
  logic [XLEN-1:0] read_addr, write_addr, write_data;
  logic [Bytes-1:0] write_strb;
  int read_beats, read_step, read_delay, write_delay;
  int writes, dptw_reads, iptw_reads, device_writes, device_reads;
  bit fail_writes = 0;
  int delay_max = 7;
  int unsigned rng = 1;

  function automatic logic [XLEN-1:0] memory_word(input logic [XLEN-1:0] addr);
    logic [XLEN-1:0] result;
    result = '0;
    if (addr >= Base && addr < Base + 131072)
      for (int b = 0; b < Bytes; b++) result[b*8+:8] = backing[int'(addr-Base)+b];
    else result = XLEN'('h13579bdf);
    return result;
  endfunction
  task automatic seed_word(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] value);
    for (int b = 0; b < Bytes; b++) backing[int'(addr-Base)+b] = value[b*8+:8];
  endtask

  assign mem.rd_req_ready = !reading;
  assign mem.rd_rsp_valid = reading && read_delay == 0;
  assign mem.rd_rsp_id = read_id;
  assign mem.rd_rsp_data = memory_word(read_addr);
  assign mem.rd_rsp_last = read_beats == 1;
  assign mem.rd_rsp_error = 0;
  assign mem.wr_req_ready = !writing;
  assign mem.wr_rsp_valid = writing && write_delay == 0;
  assign mem.wr_rsp_id = write_id;
  assign mem.wr_rsp_error = fail_writes;
  always @(posedge clock) begin
    if (reset) begin
      reading <= 0;
      writing <= 0;
      writes = 0;
      dptw_reads = 0;
      iptw_reads = 0;
      device_writes = 0;
      device_reads = 0;
    end else begin
      rng = rng * 1664525 + 1013904223;
      if (mem.rd_req_valid && mem.rd_req_ready) begin
        if ($test$plusargs("TRACE"))
          $display(
              "READ id=%0d addr=%h data=%h",
              mem.rd_req_id,
              mem.rd_req_addr,
              memory_word(
                  mem.rd_req_addr
              )
          );
        if (writing && ((mem.rd_req_addr ^ write_addr) >> $clog2(`RAPT_CACHE_LINE_BYTES)) == 0)
          $fatal(1, "read escaped before target write response addr=%h", mem.rd_req_addr);
        reading <= 1;
        if (mem.rd_req_addr == XLEN'('h10000000)) device_reads++;
        read_addr <= mem.rd_req_addr;
        read_id <= mem.rd_req_id;
        read_beats <= int'(mem.rd_req_len) + 1;
        read_step <= 1 << mem.rd_req_size;
        read_delay <= int'(rng % unsigned'(delay_max + 1));
        if (mem.rd_req_id == 4) dptw_reads++;
        if (mem.rd_req_id == 3) iptw_reads++;
      end else if (mem.rd_rsp_valid && mem.rd_rsp_ready) begin
        read_addr <= read_addr + XLEN'(read_step);
        read_beats <= read_beats - 1;
        read_delay <= int'((rng >> 8) % unsigned'(delay_max + 1));
        if (read_beats == 1) reading <= 0;
      end else if (reading && read_delay != 0) read_delay <= read_delay - 1;
      if (mem.wr_req_valid && mem.wr_req_ready) begin
        writing <= 1;
        write_addr <= mem.wr_req_addr & ~XLEN'(Bytes-1);
        write_data <= mem.wr_req_data;
        write_strb <= mem.wr_req_strb;
        write_id <= mem.wr_req_id;
        write_delay <= 16 + int'(rng % unsigned'(delay_max + 1));
      end else if (mem.wr_rsp_valid && mem.wr_rsp_ready) begin
        writing <= 0;
        if ($test$plusargs("TRACE"))
          $display("WRITE addr=%h data=%h mask=%h", write_addr, write_data, write_strb);
        writes++;
        if (fail_writes) begin
          // A failed response must leave the writeback queue owning the data.
        end else if (write_addr >= Base && write_addr < Base + 131072) begin
          for (int b = 0; b < Bytes; b++)
          if (write_strb[b]) backing[int'(write_addr-Base)+b] = write_data[b*8+:8];
        end else device_writes++;
      end else if (writing && write_delay != 0) write_delay <= write_delay - 1;
      if (writeback_error && !fail_writes) $fatal(1, "unexpected writeback error");
    end
  end

  task automatic init;
    @(negedge clock);
    reset = 1;
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    l1i_bus.arvalid = 0;
    l1i_bus.araddr = 0;
    l1i_bus.arburst = 0;
    l1i_bus.ar_ptw = 0;
    l1i_bus.rpbmt = 0;
    l1i_bus.noallocate = 0;
    writeback_drain = 0;
    fail_writes = 0;
    writeback_cbo = 0;
    writeback_cbo_invalidate = 0;
    writeback_block = 0;
    foreach (backing[b]) backing[b] = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    repeat (4) @(negedge clock);
  endtask
  task automatic store(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                       input logic [1:0] pbmt = 0);
    @(negedge clock);
    lsu_l1d.wvalid = 1;
    lsu_l1d.waddr = addr;
    lsu_l1d.wdata = data;
    lsu_l1d.walu = 8'({Bytes{1'b1}});
    lsu_l1d.wpbmt = pbmt;
    for (int n = 0; n < 10000; n++) begin
      @(posedge clock);
      if (lsu_l1d.wready) begin
        @(negedge clock);
        lsu_l1d.wvalid = 0;
        lsu_l1d.wpbmt = 0;
        repeat (4) @(negedge clock);
        return;
      end
    end
    $fatal(1, "store timeout addr=%h wb=%h", addr, dut.wb_state);
  endtask
  task automatic load(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] expected,
                      input bit atomic_access = 0);
    @(negedge clock);
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr = addr;
    lsu_l1d.ralu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    lsu_l1d.atomic_lock = atomic_access;
    for (int n = 0; n < 10000; n++) begin
      @(posedge clock);
      if (lsu_l1d.rready) begin
        if (lsu_l1d.trap || lsu_l1d.rdata != expected)
          $fatal(
              1,
              "load addr=%h expected=%h got=%h trap=%b",
              addr,
              expected,
              lsu_l1d.rdata,
              lsu_l1d.trap
          );
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        lsu_l1d.atomic_lock = 0;
        repeat (20) @(negedge clock);
        return;
      end
    end
    $fatal(1, "load timeout addr=%h", addr);
  endtask

  task automatic retry_during_writeback;
    localparam logic [XLEN-1:0] Device = XLEN'('h10000000);
    int reads_before;
    bit retried, completed;
    init();
    // Warm a device translation before making the unrelated cached word dirty.
    // The following retry must therefore collide with writeback in LD_A.
    seed_word(Base + 'h10000 + XLEN'(XLEN == 64 ? 8 : 1024),
              XLEN == 64 ? XLEN'(('h80011 << 10) | 1) : (Device >> 2) | XLEN'('hcf));
    if (XLEN == 64) seed_word(Base + 'h11000, (Device >> 2) | XLEN'('hcf));
    seed_word(Base + 'h10000 + XLEN'(XLEN == 64 ? 16 : 2048), (Base >> 2) | XLEN'('hcf));
    pmp_update.addr_we = 1;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 1;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_napot = 1;
    @(negedge clock);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    csr_bcast.mprv = 1;
    csr_bcast.mpp = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = 'h80010;
    load(Va, XLEN'('h13579bdf));
    store(Target, XLEN'('h12345678));
    reads_before = device_reads;
    retried = 0;
    completed = 0;
    @(negedge clock);
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr = Va;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.ordered = 0;
    for (int n = 0; n < 1000; n++) begin
      @(posedge clock);
      if (lsu_l1d.rretry) begin
        if (!dut.load_miss_wb_hold || lsu_l1d.rready)
          $fatal(1, "retry did not overlap a dirty writeback hold");
        retried = 1;
        break;
      end
    end
    if (!retried) $fatal(1, "translated device retry timeout");
    // Model IOQ releasing the old owner and selecting an older ordered RAM
    // load. That owner's permission must never authorize the abandoned IO.
    @(negedge clock);
    lsu_l1d.raddr = Other;
    lsu_l1d.ralu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    lsu_l1d.ordered = 1;
    for (int n = 0; n < 10000; n++) begin
      @(posedge clock);
      if (device_reads != reads_before)
        $fatal(1, "retried MMIO request borrowed the next owner's ordered permission");
      if (lsu_l1d.rready) begin
        if (lsu_l1d.trap || lsu_l1d.rdata != 0)
          $fatal(1, "replacement RAM owner received an incorrect response");
        completed = 1;
        break;
      end
    end
    if (!completed) $fatal(1, "replacement RAM load timeout");
    @(negedge clock);
    lsu_l1d.rvalid = 0;
    repeat (20) @(negedge clock);
    if (memory_word(Target) != XLEN'('h12345678))
      $fatal(1, "retry lost the dirty writeback payload");
    load(Va, XLEN'('h13579bdf));
    if (device_reads != reads_before + 1)
      $fatal(1, "ordered device retry was not issued exactly once");
    $display("PASS: RV%0d translated MMIO retry releases ownership during writeback", XLEN);
  endtask
  initial begin
    retry_during_writeback();
    $finish;
  end
  initial begin
    #20000000;
    $fatal(1, "targeted coherence timeout");
  end
endmodule

// ---- tb_l1d_pmp_shared ----
module tb_l1d_pmp_shared;
  localparam int XLEN = `RAPT_XLEN;
  localparam int AW = `RAPT_PADDR_BITS - 2;
  localparam int G = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam int N = `RAPT_PMP_NUM;
  localparam int PteSizeM1 = XLEN / 8 - 1;
  csr_bcast_if csr_bcast ();
  rapt_pkg::mem_context_t check_context;
  assign check_context = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv:
          (
          csr_bcast.priv == `RAPT_PRIV_M && csr_bcast.mprv
          ) ?
          csr_bcast.mpp
          :
          csr_bcast.priv,
          sum: csr_bcast.sum,
          mxr: csr_bcast.mxr,
          pbmte: csr_bcast.menvcfg_pbmte,
          asid: csr_bcast.satp_asid,
          version: 8'd0
      };
  pmp_state_if pmp_state ();
  logic [XLEN-1:0] load_addr, store_addr, ptw_addr;
  logic [3:0] load_size_m1;
  logic [7:0] store_walu;
  logic cmo_mgmt, tlb_hit, stlb_hit, ptw_check_active;
  logic [6:0] dtlb_pte, dstlb_pte, ptw_result_pte;
  logic [1:0] load_fault, walk_fault;
  logic [6:0] other[2];
  int unsigned rng = 32'h51d0cafe;
  function automatic int unsigned next_random();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  for (genvar g = 0; g < 2; g++) begin : models
    rapt_l1d_access #(
        .XLEN(XLEN),
        .ShareLoadWalk(g != 0)
    ) dut (
        .load_context(check_context),
        .store_context(check_context),
        .ptw_context(check_context),
        .pmp_state,
        .load_addr,
        .store_addr,
        .ptw_addr,
        .ptw_check_active,
        .load_size_m1,
        .store_walu,
        .cmo_mgmt,
`ifdef RAPT_H_EXTENSION
        .load_exec(1'b0),
        .ptw_exec(1'b0),
`endif
        .tlb_hit,
        .stlb_hit,
        .dtlb_pte,
        .dstlb_pte,
        .ptw_result_pte,
        .pmp_load_fault(load_fault[g]),
        .pmp_ptw_fault(walk_fault[g]),
        .store_unmapped_fault_mmu(other[g][0]),
        .load_unmapped_fault(other[g][1]),
        .pf_load_tlb(other[g][2]),
        .pf_store_tlb(other[g][3]),
        .pf_load_ptw(other[g][4]),
        .pf_store_ptw(other[g][5]),
        .pmp_store_fault_mmu(other[g][6])
    );
  end
  initial begin
    for (int trial = 0; trial < 10000; trial++) begin
      csr_bcast.priv = trial%3 == 0 ? `RAPT_PRIV_M
          : trial%3 == 1 ? `RAPT_PRIV_S : `RAPT_PRIV_U;
      csr_bcast.mprv = 1'(next_random());
      csr_bcast.mpp = trial%2 == 0 ? `RAPT_PRIV_S : `RAPT_PRIV_U;
      csr_bcast.sum = 1'(next_random());
      csr_bcast.mxr = 1'(next_random());
      pmp_state.pmp_cfg_r = N'(next_random());
      pmp_state.pmp_cfg_w = N'(next_random());
      pmp_state.pmp_cfg_x = N'(next_random());
      pmp_state.pmp_cfg_l = N'(next_random());
      for (int i = 0; i < N; i++) begin
        pmp_state.pmp_raw_addr[i] = AW'('h20000000 + i*(1 << G));
        pmp_state.pmp_napot_mask[i] = (AW'(1) << (1+G+(next_random()%4))) - 1'b1;
        pmp_state.pmp_mode_off[i] = (trial+i)%4 == 0 || (G != 0 && (trial+i)%4 == 2);
        pmp_state.pmp_mode_tor[i] = (trial+i)%4 == 1;
        pmp_state.pmp_mode_na4[i] = (trial+i)%4 == 2 && G == 0;
        pmp_state.pmp_mode_napot[i] = (trial+i)%4 == 3;
      end
      load_addr = XLEN'('h80000000) + XLEN'(next_random()%(2048 << G)) - 16;
      store_addr = XLEN'('h80000000) + XLEN'(next_random()%(2048 << G)) - 16;
      ptw_addr = (XLEN'('h80000000) + XLEN'(next_random()%(2048 << G)) - 16)
          & ~XLEN'(PteSizeM1);
      if (trial % 16 == 0) load_addr = '1;
      if (trial % 16 == 1) ptw_addr = '0;
      load_size_m1 = 4'(next_random());
      case (next_random() % 4)
        0: store_walu = 8'(`RAPT_SB_WSTRB);
        1: store_walu = 8'(`RAPT_SH_WSTRB);
        2: store_walu = 8'(`RAPT_SW_WSTRB);
        3: store_walu = 8'(`RAPT_SD_WSTRB);
      endcase
      cmo_mgmt = 1'(next_random());
      tlb_hit = 1'(next_random());
      stlb_hit = 1'(next_random());
      dtlb_pte = 7'(next_random());
      dstlb_pte = 7'(next_random());
      ptw_result_pte = 7'(next_random());
      for (int walk = 0; walk < 2; walk++) begin
        ptw_check_active = 1'(walk);
        #1;
        if (other[0] !== other[1])
          $fatal(1, "independent store/PMA/PTE result changed trial=%0d walk=%0d", trial, walk);
        if (walk != 0 ? (walk_fault[0] !== walk_fault[1]) : (load_fault[0] !== load_fault[1]))
          $fatal(1, "selected read PMP mismatch trial=%0d walk=%0d", trial, walk);
      end
    end
    $display("PASS: L1D shared PMP XLEN=%0d seed=51d0cafe selected=20000 independent stores=20000",
             XLEN);
    $finish;
  end
endmodule

// ---- tb_writeback ----
module tb_writeback;
  logic clock = 1'b0;
  logic [3:0] done = '0;
  always #5 clock = ~clock;

  for (genvar case_idx = 0; case_idx < 4; case_idx++) begin : g_case
    localparam int Xlen = 32 << (case_idx % 2);
    localparam bit RetryEnabled = case_idx >= 2;
    localparam int Words = 64 / (Xlen / 8);
    logic reset = 1'b1;
    logic capture_valid = 1'b0;
    logic capture_ready;
    logic [Xlen-1:0] capture_addr = Xlen'('h80000000);
    logic [Words-1:0] capture_dirty = '0;
    logic [Words*Xlen-1:0] capture_data = '0;
    logic busy, error, write_valid;
    logic retry = 1'b0;
    logic [Xlen-1:0] write_addr, write_data;
    logic write_ready = 1'b0, write_error = 1'b0;
    logic [Xlen-1:0] held_addr, held_data;

    rapt_l1d_writeback #(
        .Xlen(Xlen),
        .LineWords(Words),
        .AllowRetry(RetryEnabled)
    ) dut (
        .write_accept(1'b0),
        .read_addr('0),
        .miss_addr('0),
        .store_line('0),
        .fill_line('0),
        .target_line('0),
        .store_match(),
        .fill_match(),
        .target_match(),
        .read_match(),
        .miss_match(),
        .*
    );

    task automatic tick;
      @(posedge clock);
      #1;
    endtask

    initial begin
      tick();
      @(negedge clock);
      reset = 1'b0;
      for (int word_idx = 0; word_idx < Words; word_idx++)
      capture_data[word_idx*Xlen+:Xlen] = Xlen'('h12340000 + word_idx);
      capture_dirty = (Words'(1) << 1) | (Words'(1) << (Words - 1));
      capture_valid = 1'b1;
      tick();
      @(negedge clock);
      capture_valid = 1'b0;
      capture_addr = '0;
      capture_data = '0;
      if (!busy || capture_ready || !write_valid
          || write_addr != Xlen'('h80000000) + Xlen'(Xlen/8)
          || write_data != Xlen'('h12340001))
        $fatal(1, "capture or first dirty word failed");
      held_addr = write_addr;
      held_data = write_data;
      repeat (5) begin
        tick();
        if (write_addr !== held_addr || write_data !== held_data || !write_valid)
          $fatal(1, "write changed under backpressure");
      end
      @(negedge clock);
      write_ready = 1'b1;
      write_error = 1'b1;
      tick();
      if (!error || !busy || write_valid || capture_ready) $fatal(1, "write error lost ownership");
      @(negedge clock);
      write_ready = 1'b0;
      write_error = 1'b0;
      repeat (3) tick();
      if (write_addr !== held_addr || write_data !== held_data)
        $fatal(1, "error discarded payload");
      @(negedge clock);
      retry = 1'b1;
      tick();
      if (!RetryEnabled) begin
        repeat (5) begin
          tick();
          if (!error || !busy || write_valid || capture_ready
              || write_addr !== held_addr || write_data !== held_data)
            $fatal(1, "fail-stop must retain ownership until reset");
        end
        @(negedge clock);
        reset = 1'b1;
        tick();
        if (busy || error || write_valid) $fatal(1, "reset failed to release fail-stop");
      end else begin
        @(negedge clock);
        retry = 1'b0;
        write_ready = 1'b1;
        tick();
        if (!write_valid || write_addr != Xlen'('h80000000) + Xlen'(int'((Words-1)*(Xlen/8)))
          || write_data != Xlen'('h12340000) + Xlen'(Words-1))
          $fatal(1, "dirty mask traversal failed");
        tick();
        if (busy || !capture_ready || write_valid || error) $fatal(1, "drain failed");
        @(negedge clock);
        write_ready = 1'b0;
        capture_dirty = '0;
        capture_valid = 1'b1;
        tick();
        if (busy || write_valid) $fatal(1, "clean capture generated write");
      end
      done[case_idx] = 1'b1;
    end
  end

  initial begin
    wait (&done);
    $display("PASS: RV32/RV64 writeback masks, backpressure, fail-stop and optional retry");
    $finish;
  end
  initial begin
    #2000;
    $fatal(1, "writeback timeout");
  end
endmodule
