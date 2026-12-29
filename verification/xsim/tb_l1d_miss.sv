`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// ---- tb_cbo_set ----
module tb_cbo_set;
  localparam int LineBytes = `RAPT_CACHE_LINE_BYTES;
  localparam int WayBytes = LineBytes * (1 << `RAPT_L1D_LEN);
  localparam int Capacity = WayBytes * `RAPT_L1D_N_WAYS;
  localparam int XLEN = `RAPT_XLEN;
  localparam bit Targeted = `RAPT_L1D_WRITEBACK && `RAPT_L1D_TARGETED_COHERENCE;
  logic writeback_cbo = 0, writeback_cbo_invalidate = 0;
  logic writeback_cbo_done;
  logic [XLEN-1:6] writeback_block = '0;
  logic clock = 0, reset = 1;
  logic coherent_request = 0, coherent_write = 0, writeback_drain = 0;
  logic coherent_ready, writeback_error, writeback_idle;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  rapt_l1d #(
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
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .coherent_addr('0),
      .writeback_cbo_invalidate(writeback_cbo_invalidate),
      .*
  );
  `include "tb_l1d_defaults.svh"
  int reads = 0;
  function automatic logic [XLEN-1:0] word_at(input logic [XLEN-1:0] addr);
    return (addr * XLEN'('h1020305)) ^ XLEN'('hfedcba9876543210);
  endfunction

  task automatic load(input logic [XLEN-1:0] addr, input bit hot, input bit clear_with_fill = 0);
    bit responded;
    int before_reads;
    @(negedge clock);
    before_reads = reads;
    responded = 0;
    lsu_l1d.raddr = addr;
    lsu_l1d.ralu = XLEN == 64 ? 5'b00011 : 5'b00010;
    lsu_l1d.rvalid = 1;
    for (int cycle = 0; cycle < 100; cycle++) begin
      @(negedge clock);
      if (lsu_l1d.rready) begin
        if (lsu_l1d.trap || lsu_l1d.rdata != word_at(addr))
          $fatal(1, "load addr=%h got=%h expected=%h", addr, lsu_l1d.rdata, word_at(addr));
        if (clear_with_fill && !Targeted) begin
          cmu_bcast.cbo_block = addr[XLEN-1:6];
          cmu_bcast.cbo_inval = 1;
        end
        @(posedge clock);
        @(negedge clock);
        cmu_bcast.cbo_inval = 0;
        lsu_l1d.rvalid = 0;
        l1d_bus.rvalid = 0;
        repeat (3) @(negedge clock);
        if (hot && reads != before_reads) $fatal(1, "resident D word missed addr=%h", addr);
        // The integrated WB path starts precommit maintenance only after
        // earlier refill installation is idle; emulate that caller contract.
        if (clear_with_fill && Targeted) invalidate(addr);
        return;
      end
      if (l1d_bus.arvalid && !responded) begin
        if (l1d_bus.araddr != addr || l1d_bus.ar_ptw)
          $fatal(1, "unexpected D refill address=%h expected=%h", l1d_bus.araddr, addr);
        reads++;
        responded = 1;
        // Acceptance and response are deliberately separated.
        @(posedge clock);
        repeat (2) @(negedge clock);
        l1d_bus.rdata = word_at(addr);
        l1d_bus.rvalid = 1;
      end
    end
    $fatal(1, "load timeout addr=%h", addr);
  endtask
  task automatic invalidate(input logic [XLEN-1:0] va);
    @(negedge clock);
    if (Targeted) begin
      for (int cycle = 0; cycle < 100 && !lsu_l1d.idle; cycle++) @(negedge clock);
      if (!lsu_l1d.idle) $fatal(1, "CBO started before older refill installation was idle");
      writeback_block = va[XLEN-1:6];
      writeback_cbo_invalidate = 1;
      writeback_cbo = 1;
      for (int cycle = 0; cycle < 100 && !writeback_cbo_done; cycle++) @(negedge clock);
      if (!writeback_cbo_done) $fatal(1, "targeted CBO did not finish");
      @(negedge clock);
      writeback_cbo = 0;
      writeback_cbo_invalidate = 0;
    end
    cmu_bcast.cbo_block = va[XLEN-1:6];
    cmu_bcast.cbo_inval = 1;
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.cbo_inval = 0;
    cmu_bcast.flush_pipe = 0;
    repeat (3) @(negedge clock);
  endtask
  initial begin
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    l1d_bus.rready = 1;
    repeat (4) @(negedge clock);
    reset = 0;
    // Populate every word, set and way. With partial fills, filling all words
    // also avoids imposing a particular replacement policy on this test.
    for (int offset = 0; offset < Capacity; offset += XLEN / 8)
    load(XLEN'(32'h80000000 + offset), 0);
    for (int offset = 0; offset < Capacity; offset += XLEN / 8)
    load(XLEN'(32'h80000000 + offset), 1);
    for (int alias_id = 0; alias_id < 2; alias_id++) begin
      logic [XLEN-1:0] block_addr;
      // WB receives the translated physical block. The WT commit pulse keeps
      // its conservative index-based invalidation of all matching ways.
      block_addr = Targeted ? XLEN'('h8000003f + (alias_id % `RAPT_L1D_N_WAYS) * WayBytes)
          : XLEN'('h4000003f + alias_id * 'h12345000);
      invalidate(block_addr);
      for (int offset = 0; offset < Capacity; offset += XLEN / 8) begin
        logic [XLEN-1:0] addr;
        bit invalidated;
        int before_reads;
        addr = XLEN'('h80000000 + offset);
        invalidated = Targeted ? addr[XLEN-1:6] == block_addr[XLEN-1:6] : (offset % WayBytes) < 64;
        before_reads = reads;
        load(addr, !invalidated);
        if (invalidated && reads != before_reads + 1)
          $fatal(1, "CBO left target word valid addr=%h", addr);
        load(addr, 1);
      end
    end
    // Translation maintenance preserves physically tagged cache contents.
    @(negedge clock);
    cmu_bcast.fence_time = 1;
    @(negedge clock);
    cmu_bcast.fence_time = 0;
    repeat (3) @(negedge clock);
    for (int offset = 0; offset < Capacity; offset += LineBytes) begin
      load(XLEN'(32'h80000000 + offset), 1);
    end
    // A returned word schedules its tag update before maintenance completes.
    // WT tests the clear/fill edge; WB waits for that earlier installation.
    invalidate(XLEN'('h8000003f));
    load(XLEN'('h80000000) + XLEN'(XLEN / 8), 0, 1);
    begin
      int before_reads;
      before_reads = reads;
      load(XLEN'('h80000000) + XLEN'(XLEN / 8), 0);
      if (reads != before_reads + 1) $fatal(1, "pending fill resurrected cleared set");
      load(XLEN'('h80000040), 1);
    end
    $display("PASS: CBO RV%0d line=%0d sets=%0d ways=%0d, scope and translation preserved", XLEN,
             LineBytes, 1 << `RAPT_L1D_LEN, `RAPT_L1D_N_WAYS);
    $finish;
  end
  initial begin
    #2000000;
    $fatal(1, "CBO test timeout");
  end
endmodule

// ---- tb_cbo_tlb ----
module tb_cbo_tlb #(
    parameter bit L2Tlb = 0
);
  localparam int LineBytes = `RAPT_CACHE_LINE_BYTES;
  localparam int WayBytes = LineBytes * (1 << `RAPT_L1D_LEN);
  localparam int Capacity = WayBytes * `RAPT_L1D_N_WAYS;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  rapt_pkg::l2tlb_req_t l2_req [2];
  rapt_pkg::l2tlb_rsp_t l2_rsp [2];
  logic [1:0] l2_ready;
  rapt_l2tlb shared_tlb (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clock),
      .reset(reset),
      .flush((`RAPT_SFENCE_SELECTIVE == 0) && cmu_bcast.fence_time),
      .cancel(cmu_bcast.fence_time || cmu_bcast.flush_pipe),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .req_i(l2_req),
      .ready_o(l2_ready),
      .rsp_o(l2_rsp)
  );
  rapt_l1d #(
      .WriteBack(L2Tlb ? 1'b1 : `RAPT_L1D_WRITEBACK),
      .L2Tlb(L2Tlb),
      .LineRefill(0)
  ) dut (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(l2_req[0]),
      .l2tlb_ready_i(l2_ready[0]),
      .l2tlb_rsp_i(l2_rsp[0]),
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
  `include "tb_l1d_defaults.svh"
  task automatic translate(input bit hot);
    bit responded;
    responded = 0;
    @(negedge clock);
    exu_l1d.valid = 1;
    for (int cycle = 0; cycle < 100; cycle++) begin
      #1;
      if (hot && L2Tlb && (l1d_bus.awvalid || l1d_bus.wvalid))
        $fatal(1, "L2 TLB hit unexpectedly drained dirty data");
      if (exu_l1d.trap) $fatal(1, "CMO translation trapped cause=%h", exu_l1d.cause);
      if (exu_l1d.ready) begin
        if (exu_l1d.paddr != XLEN'('h8000003f)) $fatal(1, "CMO translated PA wrong");
        @(posedge clock);
        @(negedge clock);
        exu_l1d.valid = 0;
        repeat (3) @(negedge clock);
        return;
      end
      if (l1d_bus.arvalid) begin
        if (hot || responded || !l1d_bus.ar_ptw) $fatal(1, "unexpected PTW after CBO");
        if (l1d_bus.araddr != XLEN'('h80001000) + XLEN'(XLEN == 64 ? 8 : 1024))
          $fatal(1, "unexpected root PTE address %h", l1d_bus.araddr);
        responded = 1;
        @(posedge clock);
        @(negedge clock);
        // Leaf at the root: aligned 1 GiB (Sv39) / 4 MiB (Sv32), R/W/A/D.
        l1d_bus.rdata = XLEN'('h200000c7);
        l1d_bus.ptw_rvalid = 1;
        @(posedge clock);
        @(negedge clock);
        l1d_bus.ptw_rvalid = 0;
      end else @(negedge clock);
    end
    $fatal(1, "CMO translation timeout");
  endtask
  initial begin
    l2_req[1] = '0;
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    l1d_bus.rready = 1;
    repeat (4) @(negedge clock);
    reset = 0;
    if (L2Tlb) begin
      // The shared TLB may initialize RAM validity before accepting a lookup.
      for (int cycle = 0; cycle < `RAPT_L2TLB_ENTRIES + 2 && !(|l2_ready); cycle++)
      @(negedge clock);
      if (!(|l2_ready)) $fatal(1, "shared TLB initialization retained request backpressure");
    end
    // Translation has S/U effective privilege; permit the page-table and
    // data RAM explicitly instead of combining M-mode PMP bypass with MMU.
    csr_bcast.priv = `RAPT_PRIV_S;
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
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = ('h80001);
    exu_l1d.mmu_en = 1;
    exu_l1d.vaddr = XLEN'('h4000003f);
    exu_l1d.cmo_mgmt = 1;
    exu_l1d.walu = `RAPT_CBO_MGMT_WALU;
    lsu_l1d.raddr = XLEN'('h4000003f);
    translate(0);
    if (!dut.tlb_hit || !dut.stlb_hit) $fatal(1, "PTW did not cross-fill DTLB/DSTLB");
    cmu_bcast.cbo_inval = 1;
    cmu_bcast.cbo_block = 0;
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.cbo_inval = 0;
    cmu_bcast.flush_pipe = 0;
    repeat (3) @(negedge clock);
    if (!dut.tlb_hit || !dut.stlb_hit) $fatal(1, "CBO invalidated DTLB/DSTLB");
    translate(1);
    cmu_bcast.sfence_all_vpn = 1;
    cmu_bcast.sfence_all_asid = 1;
    cmu_bcast.sfence_vpn = 0;
    cmu_bcast.sfence_asid = 0;
    cmu_bcast.sfence_valid = `RAPT_SFENCE_SELECTIVE != 0;
    cmu_bcast.fence_time = 1;
    @(negedge clock);
    cmu_bcast.fence_time = 0;
    cmu_bcast.sfence_valid = 0;
    repeat (3) @(negedge clock);
    if (dut.tlb_hit || dut.stlb_hit) $fatal(1, "global fence failed to clear TLBs");
    if (L2Tlb) begin
      // Model a translation filled by the instruction walker. A cold data
      // L1 must consume it without issuing any PTE read, then warm both views.
      l2_req[1].valid = 1;
      l2_req[1].fill = 1;
      l2_req[1].vtag = exu_l1d.vaddr[XLEN-1:12];
      l2_req[1].asid = exu_l1d.mem_context.asid;
      l2_req[1].root = csr_bcast.satp_ppn;
      l2_req[1].pbmte = exu_l1d.mem_context.pbmte;
      l2_req[1].sbe = csr_bcast.sbe;
      l2_req[1].ptag = (XLEN-10)'('h80000);
      l2_req[1].pte = 7'h63;
      #1;
      if (!l2_ready[1]) $fatal(1, "other walker fill was not accepted");
      @(posedge clock);
      @(negedge clock);
      l2_req[1] = '0;
      // Keep an unrelated dirty word resident while the L1 TLB is cold.
      // No B response is supplied: draining before the L2 lookup deadlocks.
      lsu_l1d.waddr = XLEN'('h80005000);
      lsu_l1d.wdata = XLEN'('h12345678);
      lsu_l1d.walu = 8'({XLEN / 8{1'b1}});
      lsu_l1d.wvalid = 1;
      for (int n = 0; n < 30 && !lsu_l1d.wready; n++) @(negedge clock);
      if (!lsu_l1d.wready) $fatal(1, "dirty word store stalled");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.wvalid = 0;
      repeat (4) @(negedge clock);
      if (!dut.dirty_any) $fatal(1, "test requires a dirty cache line");
      translate(1);
      if (!dut.dirty_any) $fatal(1, "L2 TLB hit drained dirty cache line");
      if (!dut.tlb_hit || !dut.stlb_hit) $fatal(1, "L2 hit did not cross-fill DTLB/DSTLB");
    end
    $display("PASS: CBO RV%0d real PTW, translated PA, preserves DTLB/DSTLB, global flush retained",
             XLEN);
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "TLB test timeout");
  end
endmodule

// ---- tb_mshr_cache ----
module tb_mshr_cache;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Words = `RAPT_CACHE_LINE_BYTES / (XLEN / 8);
  bit clock = 0;
  always #5 clock = ~clock;
  logic reset = 1;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  rapt_l1d #(
      .WriteBack(1'b0)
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
  `include "tb_l1d_defaults.svh"
  string mshr_trace;
  initial
    if ($value$plusargs("MSHR_RSP_TRACE=%s", mshr_trace)) begin
      $dumpfile(mshr_trace);
      $dumpvars(0, tb_mshr_cache);
    end
  int requests = 0;
  localparam int Entries = `RAPT_L1D_MSHRS;
  logic [XLEN-1:0] issued_addr[Entries];
  logic [Entries-1:0] outstanding = 0;
  always @(posedge clock)
    if (!reset && l1d_bus.arvalid && l1d_bus.rready) begin
      if (!l1d_bus.ar_mshr || l1d_bus.ar_ptw || l1d_bus.arlen != 8'(Words - 1))
        $fatal(
            1,
            "tagged read: mshr=%b ptw=%b len=%d eligible=%b safe=%b allow=%b amo=%b misalign=%b",
            l1d_bus.ar_mshr,
            l1d_bus.ar_ptw,
            l1d_bus.arlen,
            dut.mshr_eligible,
            dut.refill_safe,
            lsu_l1d.replay_allowed,
            dut.l1d_atomic_lock,
            dut.l1d_orig_misaligned
        );
      if (outstanding[l1d_bus.ar_mshr_id]) $fatal(1, "MSHR ID reused before RLAST");
      issued_addr[l1d_bus.ar_mshr_id] = l1d_bus.araddr;
      outstanding[l1d_bus.ar_mshr_id] = 1;
      requests++;
    end
  function automatic logic [XLEN-1:0] value(input logic [XLEN-1:0] a);
    return a ^ XLEN'('h12345678);
  endfunction
  task automatic permission_probe(input logic [XLEN-1:0] address, input bit denied);
    int before_requests;
    bit finished;
    before_requests = requests;
    finished = 0;
    @(negedge clock);
    lsu_l1d.rvalid = 1;
    lsu_l1d.rprobe = 1;
    lsu_l1d.raddr = address;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    for (int cycle = 0; cycle < 100 && !finished; cycle++) begin
      @(posedge clock);
      if (l1d_bus.arvalid || lsu_l1d.rmiss || dut.mshr_busy)
        $fatal(1, "permission probe issued data traffic or allocated an MSHR");
      if (lsu_l1d.rready) begin
        if (lsu_l1d.trap != denied) $fatal(1, "permission probe returned incorrect permissions");
        if (!denied && lsu_l1d.rnonidempotent != rapt_pkg::addr_device(address))
          $fatal(1, "permission probe lost the device attribute");
        finished = 1;
      end
    end
    if (!finished || requests != before_requests) $fatal(1, "permission probe did not complete");
    @(negedge clock);
    lsu_l1d.rvalid = 0;
    lsu_l1d.rprobe = 0;
    repeat (3) @(negedge clock);
  endtask
  task automatic lookup(input logic [XLEN-1:0] a, input bit miss, input bit fault = 0);
    @(negedge clock);
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr  = a;
    lsu_l1d.ralu   = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    for (int n = 0; n < 100; n++) begin
      @(posedge clock);
      if (lsu_l1d.rmiss || lsu_l1d.rready) begin
        if (lsu_l1d.rmiss != miss || (lsu_l1d.rready && lsu_l1d.trap != fault))
          $fatal(
              1,
              "addr=%h expected miss/trap=%b%b got miss/ready/trap=%b%b%b",
              a,
              miss,
              fault,
              lsu_l1d.rmiss,
              lsu_l1d.rready,
              lsu_l1d.trap
          );
        if (!miss && !fault && lsu_l1d.rdata != value(a))
          $fatal(1, "wrong replay data addr=%h got=%h", a, lsu_l1d.rdata);
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        repeat (3) @(negedge clock);
        return;
      end
    end
    $fatal(1, "lookup did not release or complete %h", a);
  endtask
  task automatic refill(input int id, input int bad_word = -1, input int first_word = 0);
    if (!outstanding[id]) $fatal(1, "no outstanding ID %0d", id);
    for (int w = first_word; w < Words; w++) begin
      @(negedge clock);
      l1d_bus.rvalid = 1;
      l1d_bus.r_mshr = 1;
      l1d_bus.r_mshr_id = 3'(id);
      l1d_bus.rdata = value(issued_addr[id] + (XLEN'(w) << $clog2(XLEN / 8)));
      l1d_bus.rerr = w == bad_word;
      l1d_bus.rlast = w == Words - 1;
      @(negedge clock);
      l1d_bus.rvalid = 0;
      l1d_bus.r_mshr = 0;
      l1d_bus.rlast  = 0;
      l1d_bus.rerr   = 0;
    end
    outstanding[id] = 0;
  endtask
  task automatic response_stage_probe(input bit cancel);
    logic [XLEN-1:0] addr;
    int id;
    reset = 1;
    init_l1d_inputs();
    outstanding = 0;
    requests = 0;
    repeat (3) @(negedge clock);
    reset = 0;
    lsu_l1d.replay_allowed = 1;
    l1d_bus.rready = 1;
    addr = cancel ? XLEN'('h80001100) : XLEN'('h80001000);
    lookup(addr, 1);
    id = outstanding[0] ? 0 : 1;
    @(negedge clock);
    l1d_bus.rvalid = 1;
    l1d_bus.r_mshr = 1;
    l1d_bus.r_mshr_id = 3'(id);
    l1d_bus.rdata = value(addr);
    l1d_bus.rlast = 0;
    @(negedge clock);
    l1d_bus.rvalid = 0;
    l1d_bus.r_mshr = 0;
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr  = addr;
    lsu_l1d.ralu   = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    for (int n = 0; n < 20 && !dut.mshr_complete; n++) @(negedge clock);
    if (!dut.mshr_complete || lsu_l1d.rready || lsu_l1d.rdata != '0)
      $fatal(1, "MSHR response bypassed the local register");
    @(negedge clock);
    if (!lsu_l1d.rready || lsu_l1d.rdata != value(addr))
      $fatal(1, "registered MSHR response lost ready or data");
    if (!cancel) begin
      lsu_l1d.rvalid = 0;
      #1;
      if (lsu_l1d.rready) $fatal(1, "paused owner accepted a buffered MSHR response");
      repeat (2) @(negedge clock);
      if (dut.l1d_state != 3'b110 || dut.mshr_rsp_data_q != value(addr))
        $fatal(1, "MSHR response did not remain buffered during backpressure");
      lsu_l1d.rvalid = 1;
      #1;
      if (!lsu_l1d.rready) $fatal(1, "buffered MSHR response did not resume");
    end else begin
      cmu_bcast.flush_pipe = 1;
      #1;
      if (lsu_l1d.rready) $fatal(1, "flush did not cancel registered MSHR response");
    end
    @(negedge clock);
    lsu_l1d.rvalid = 0;
    cmu_bcast.flush_pipe = 0;
    if (lsu_l1d.rready) $fatal(1, "MSHR response remained valid after ownership ended");
  endtask
  initial begin
    init_l1d_inputs();
    if ($test$plusargs("MSHR_RSP_ONLY")) begin
      response_stage_probe(0);
      response_stage_probe(1);
      $display("PASS: minimal registered MSHR response and flush RV%0d", XLEN);
      $finish;
    end
    lsu_l1d.rvalid_b = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    lsu_l1d.replay_allowed = 1;
    l1d_bus.rready = 1;
    if (rapt_pkg::VectorEnable) begin
      permission_probe(XLEN'('h80002000), 0);
      permission_probe(XLEN'('h10000040), 0);
      csr_bcast.priv = `RAPT_PRIV_U;
      permission_probe(XLEN'('h80002000), 1);
      csr_bcast.priv = `RAPT_PRIV_M;
    end
    lookup(XLEN'('h80000000), 1);
    lookup(XLEN'('h80000100), 1);
    lookup(XLEN'('h80000008), 1);  // secondary miss, same line
    lookup(XLEN'('h80000200), 1);  // full table, wait for progress
    if (requests != 2 || outstanding != Entries'(3)) $fatal(1, "miss merge/capacity failed");
    refill(1);  // Return distinct IDs out of order.
    lookup(XLEN'('h80000100), 0);
    refill(0);
    lookup(XLEN'('h80000000), 0);
    lookup(XLEN'('h80000008), 0);
    if (requests != 2) $fatal(1, "replay issued duplicate AR");
    // Buffered data cannot bypass permissions on replay. With no PMP entries,
    // U-mode denies RAM even though this physical line was fetched in M-mode.
    csr_bcast.priv = `RAPT_PRIV_U;
    lookup(XLEN'('h80000010), 0, 1);
    csr_bcast.priv = `RAPT_PRIV_M;
    lookup(XLEN'('h80000010), 0);
    if (requests != 2) $fatal(1, "permission replay emitted unexpected AR");
    lookup(XLEN'('h80000200), 1);
    repeat (3) @(negedge clock);
    if (requests != 3) $fatal(1, "completed entry not reusable");
    // A branch redirect cancels the requester but may retain its physical fill.
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.flush_pipe = 0;
    for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i);
    lookup(XLEN'('h80000200), 0);
    // A memory context change kills an issued miss but still drains its bus ID.
    lookup(XLEN'('h80000280), 1);
    cmu_bcast.mem_context_invalidate = 1;
    @(negedge clock);
    cmu_bcast.mem_context_invalidate = 0;
    for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i);
    lookup(XLEN'('h80000280), 1);
    for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i, 0);
    lookup(XLEN'('h80000280), 0, 1);
    // Error is per beat: another word of this buffered line remains usable.
    lookup(XLEN'('h80000288), 0);
    // A committed write cannot overtake a pending refill; after it drains,
    // its buffered line is invalidated before the store is accepted.
    lookup(XLEN'('h80000300), 1);
    lsu_l1d.wvalid = 1;
    lsu_l1d.waddr  = XLEN'('h80000300);
    lsu_l1d.walu   = 8'((1 << (XLEN / 8)) - 1);
    lsu_l1d.wdata  = XLEN'(77);
    #1;
    if (lsu_l1d.wready || l1d_bus.awvalid || l1d_bus.wvalid)
      $fatal(1, "store overtook pending refill");
    for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i);
    repeat (3) @(negedge clock);
    if (!lsu_l1d.wready) $fatal(1, "store blocked after refill drain");
    lsu_l1d.wvalid = 0;
    // This store was already pending at RLAST and cancelled installation.
    lookup(XLEN'('h80000308), 1);
    for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i);
    // Backpressured, not-yet-accepted requests can be cancelled immediately.
    @(negedge clock);
    cmu_bcast.mem_context_invalidate = 1;
    @(negedge clock);
    cmu_bcast.mem_context_invalidate = 0;
    l1d_bus.rready = 0;
    lookup(XLEN'('h80000400), 1);
    repeat (3) @(negedge clock);
    if (!l1d_bus.arvalid || !l1d_bus.ar_mshr) $fatal(1, "lost stalled request");
    cmu_bcast.mem_context_invalidate = 1;
    @(negedge clock);
    cmu_bcast.mem_context_invalidate = 0;
    repeat (3) @(negedge clock);
    if (l1d_bus.arvalid || dut.mshr_busy) $fatal(1, "unissued cancellation did not free entry");
    // The first demanded beat must be consumable while the rest is stalled.
    l1d_bus.rready = 1;
    lookup(XLEN'('h80000500), 1);
    begin
      int id;
      id = outstanding[0] ? 0 : 1;
      @(negedge clock);
      l1d_bus.rvalid = 1;
      l1d_bus.r_mshr = 1;
      l1d_bus.r_mshr_id = 3'(id);
      l1d_bus.rdata = value(issued_addr[id]);
      l1d_bus.rlast = 0;
      @(negedge clock);
      l1d_bus.rvalid = 0;
      l1d_bus.r_mshr = 0;
      lookup(XLEN'('h80000500), 0);
      if (!dut.mshr_busy) $fatal(1, "early return released burst ownership");
      lookup(XLEN'('h80000500) + XLEN'(XLEN / 8), 1);
      refill(id, -1, 1);
      lookup(XLEN'('h80000500) + XLEN'(XLEN / 8), 0);
      // Once a line is installed, an unrelated store must preserve it and
      // a same-line word store must preserve the other installed words.
      lsu_l1d.wvalid = 1;
      lsu_l1d.waddr  = XLEN'('h80000500);
      lsu_l1d.walu   = 8'((1 << (XLEN / 8)) - 1);
      lsu_l1d.wdata  = XLEN'(77);
      repeat (3) @(negedge clock);
      lsu_l1d.wvalid = 0;
      lookup(XLEN'('h80000500) + XLEN'(XLEN / 8), 0);
    end
    // Hold an unrelated store through RLAST so the completed buffer cannot
    // install yet. Selective invalidation must retain this buffered line.
    lookup(XLEN'('h80000600), 1);
    lsu_l1d.wvalid = 1;
    lsu_l1d.waddr  = XLEN'('h80000700);
    lsu_l1d.walu   = 8'((1 << (XLEN / 8)) - 1);
    lsu_l1d.wdata  = XLEN'(77);
    for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i);
    repeat (3) @(negedge clock);
    lsu_l1d.wvalid = 0;
    lookup(XLEN'('h80000600), 0);
    // Cache-installed lines must release capacity even when their original
    // consumers never replay through the buffer (cache/B hits can do that).
    @(negedge clock);
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.flush_pipe = 0;
    for (int line = 0; line < 3; line++) begin
      int before_requests;
      before_requests = requests;
      lookup(XLEN'('h80000800) + XLEN'(line * 256), 1);
      if (requests != before_requests + 1)
        $fatal(1, "installed unconsumed lines blocked MSHR replacement");
      for (int i = 0; i < Entries; i++) if (outstanding[i]) refill(i);
      repeat (4) @(negedge clock);
    end
    $display("PASS: MSHR cache RV%0d, merge, replay, reverse responses, flush and beat errors",
             XLEN);
    $finish;
  end
  initial begin
    #200000;
    $fatal(1, "MSHR cache timeout");
  end
endmodule

// ---- tb_mshr_fill_selection ----
module tb_mshr_fill_selection #(
    parameter int Entries = 4
);
  localparam int Xlen  = `RAPT_XLEN;
  localparam int Words = 64 / (Xlen / 8);
  bit clock = 0;
  always #5 clock = ~clock;
  logic reset = 1;
  logic invalidate, invalidate_line;
  logic [Xlen-1:0] invalidate_addr;
  logic fill_ready;
  logic lookup_valid, cache_hit;
  logic [Xlen-1:0] lookup_addr;
  logic [7:0] lookup_version;
  logic req_ready, rsp_valid, rsp_error, rsp_last;
  logic [2:0] rsp_id;
  logic [Xlen-1:0] rsp_data;
  logic fill_valid[2];
  logic [Xlen-1:0] fill_addr[2];
  logic [Words-1:0] fill_mask[2];
  logic [Words*Xlen-1:0] fill_data[2];
  logic lookup_ready[2], lookup_error[2], lookup_wait[2], lookup_buffered[2];
  logic [Xlen-1:0] lookup_data[2];
  logic busy[2], wake[2], req_valid[2];
  logic [2:0] req_id[2];
  logic [Xlen-1:0] req_addr[2];

  `define MSHR_TEST_PORTS(N) \
    .clock, .reset, .invalidate, .invalidate_line, .invalidate_addr, \
    .invalidate_range(1'b0), .invalidate_first_line('0), .invalidate_last_line('0), \
    .fill_valid(fill_valid[N]), .fill_ready, .fill_addr(fill_addr[N]), \
    .fill_mask(fill_mask[N]), .fill_data(fill_data[N]), .lookup_valid, \
    .cache_hit, .lookup_addr, .lookup_version, .lookup_ready(lookup_ready[N]), \
    .lookup_error(lookup_error[N]), .lookup_wait(lookup_wait[N]), \
    .lookup_buffered(lookup_buffered[N]), .lookup_data(lookup_data[N]), \
    .busy(busy[N]), .wake(wake[N]), .req_valid(req_valid[N]), \
    .req_id(req_id[N]), .req_addr(req_addr[N]), .req_ready, \
    .req_wb_blocked(1'b0), .wb_retired(1'b0), \
    .rsp_valid, .rsp_id, .rsp_data, .rsp_error, .rsp_last, \
    .store_valid(1'b0), .store_fire(1'b0), .store_alloc(1'b0), \
    .store_addr('0), .store_data('0), .store_strobe('0), \
    .store_line_busy(), .store_match(), .store_free(), .store_pending(), .lookup_store_match(), \
    .unread_line_lost(), \
    .prefetch_valid(1'b0), .prefetch_addr('0), .prefetch_version('0), \
    .prefetch_accept(), .fill_dirty(), .fill_store_lost(), .fill_owned()

  rapt_l1d_mshr #(
      .Xlen(Xlen),
      .Entries(Entries),
      .LineBytes(64)
  ) gold (
      `MSHR_TEST_PORTS(0)
  );
  rapt_l1d_mshr #(
      .Xlen(Xlen),
      .Entries(Entries),
      .LineBytes(64),
      .StallFillOnLineInvalidate(1'b1)
  ) dut (
      `MSHR_TEST_PORTS(1)
  );
  `undef MSHR_TEST_PORTS

  logic [Entries-1:0] outstanding = '0;
  int beats[Entries];
  int cycles = 0;
  int accepted_requests = 0;
  int accepted_fills = 0;
  int response_beats = 0;
  int invalidation_cycles = 0;
  int masked_fills = 0;
  int invalidated_selected = 0;
  int killed_drain_beats = 0;
  int simultaneous_last_invalidation = 0;
  int global_live_flushes = 0;
  int unsigned rng = 32'h31415926;
  int run_cycles = 50000;
  string trace_path;

  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  always @(posedge clock) begin
    if (reset) begin
      outstanding = '0;
      for (int e = 0; e < Entries; e++) beats[e] = 0;
    end else begin
      cycles++;
      for (int v = 1; v < 2; v++) begin
        if ({lookup_ready[v], lookup_error[v], lookup_wait[v], lookup_buffered[v],
             lookup_data[v], busy[v], wake[v], req_valid[v], req_id[v], req_addr[v]}
            !== {lookup_ready[0], lookup_error[0], lookup_wait[0], lookup_buffered[0],
                 lookup_data[0], busy[0], wake[0], req_valid[0], req_id[0], req_addr[0]})
          $fatal(1, "control/request mismatch variant=%0d cycle=%0d", v, cycles);
        if (!invalidate_line
            && {fill_valid[v], fill_addr[v], fill_mask[v], fill_data[v]}
            !== {fill_valid[0], fill_addr[0], fill_mask[0], fill_data[0]})
          $fatal(1, "fill payload mismatch variant=%0d cycle=%0d", v, cycles);
        if ((fill_valid[v] && fill_ready) !== (fill_valid[0] && fill_ready))
          $fatal(1, "fill transfer mismatch variant=%0d cycle=%0d", v, cycles);
      end
      if (invalidate_line) begin
        invalidation_cycles++;
        if (fill_ready || fill_valid[1]) $fatal(1, "exclusive-fill contract violated");
        if (fill_valid[0]) masked_fills++;
        if (dut.valid[dut.fill_id] && dut.done[dut.fill_id]
            && !dut.installed[dut.fill_id] && !dut.killed[dut.fill_id]
            && fill_addr[1][Xlen-1:6] == invalidate_addr[Xlen-1:6])
          invalidated_selected++;
      end
      if (invalidate && |outstanding) global_live_flushes++;
      if (req_valid[0] && req_ready) begin
        if (int'(req_id[0]) >= Entries || outstanding[req_id[0]])
          $fatal(1, "request reused live ID");
        outstanding[req_id[0]] = 1;
        beats[req_id[0]] = 0;
        accepted_requests++;
      end
      if (rsp_valid) begin
        if (!outstanding[rsp_id] || rsp_last != (beats[rsp_id] == Words - 1))
          $fatal(1, "invalid response stimulus");
        response_beats++;
        if (gold.killed[rsp_id]) killed_drain_beats++;
        if (rsp_last && (invalidate || invalidate_line)) simultaneous_last_invalidation++;
        if (rsp_last) outstanding[rsp_id] = 0;
        else beats[rsp_id]++;
      end
      if (fill_valid[0] && fill_ready) accepted_fills++;
      // Inspect next state after the edge: the alternate payload policy must
      // not change ownership, received data, errors, replacement, or progress.
      #1;
      if ({gold.valid, gold.sent, gold.done, gold.killed, gold.consumed,
           gold.installed, gold.replace_q}
          !== {dut.valid, dut.sent, dut.done, dut.killed, dut.consumed,
               dut.installed, dut.replace_q})
        $fatal(1, "exclusive next-state mismatch cycle=%0d", cycles);
      for (int e = 0; e < Entries; e++) begin
        if ({gold.tag[e], gold.version[e], gold.beat[e], gold.errors[e],
             gold.received[e], gold.waiting[e]}
            !== {dut.tag[e], dut.version[e], dut.beat[e], dut.errors[e],
                 dut.received[e], dut.waiting[e]})
          $fatal(1, "exclusive entry metadata mismatch cycle=%0d entry=%0d", cycles, e);
        for (int w = 0; w < Words; w++) begin
          if (gold.data[e][w] !== dut.data[e][w])
            $fatal(1, "entry data mismatch cycle=%0d entry=%0d word=%0d", cycles, e, w);
        end
      end
    end
  end

  initial begin
    invalidate = 0;
    invalidate_line = 0;
    invalidate_addr = '0;
    fill_ready = 0;
    lookup_valid = 0;
    cache_hit = 0;
    lookup_addr = '0;
    lookup_version = '0;
    req_ready = 0;
    rsp_valid = 0;
    rsp_id = '0;
    rsp_data = '0;
    rsp_error = 0;
    rsp_last = 0;
    rng ^= 32'(Xlen + Entries);
    void'($value$plusargs("SEED=%d", rng));
    void'($value$plusargs("CYCLES=%d", run_cycles));
    if ($value$plusargs("TRACE=%s", trace_path)) begin
      $dumpfile(trace_path);
      $dumpvars(0, tb_mshr_fill_selection);
    end
    repeat (4) @(negedge clock);
    reset = 0;
    for (int n = 0; n < run_cycles; n++) begin
      int selected;
      @(negedge clock);
      // Hold completed fills occasionally to exercise line kills against
      // multiple ready entries, rather than only empty-table invalidation.
      invalidate = random_word() % 251 == 0;
      invalidate_line = random_word() % 5 == 0;
      invalidate_addr = Xlen'('h80000000 + 64 * (random_word() % 16));
      if (random_word() % 3 == 0) invalidate_addr = fill_addr[1];
      fill_ready = !invalidate_line && random_word() % 3 == 0;
      lookup_valid = random_word() % 4 != 0;
      cache_hit = random_word() % 8 == 0;
      lookup_addr = Xlen'('h80000000 + 64 * (random_word() % 16)
                         + (Xlen / 8) * (random_word() % Words));
      lookup_version = 8'(random_word() % 4);
      req_ready = random_word() % 4 != 0;
      rsp_valid = 0;
      rsp_last = 0;
      rsp_error = 0;
      selected = int'(random_word() % Entries);
      for (int e = 0; e < Entries; e++) begin
        int id;
        id = (selected + e) % Entries;
        if (!rsp_valid && outstanding[id] && random_word() % 4 != 0) begin
          rsp_valid = 1;
          rsp_id = 3'(id);
          rsp_last = beats[id] == Words - 1;
          rsp_error = random_word() % 31 == 0;
          rsp_data = Xlen'(random_word());
          if (Xlen == 64) rsp_data = (rsp_data << 32) | Xlen'(random_word());
        end
      end
    end
    @(negedge clock);
    if (accepted_requests < 100 || accepted_fills < 20 || masked_fills < 5
        || invalidated_selected < 5 || killed_drain_beats < 20
        || simultaneous_last_invalidation < 10 || global_live_flushes < 5)
      $fatal(
          1,
          "vacuous: req=%0d fill=%0d masked=%0d selected=%0d killed=%0d last=%0d flush=%0d",
          accepted_requests,
          accepted_fills,
          masked_fills,
          invalidated_selected,
          killed_drain_beats,
          simultaneous_last_invalidation,
          global_live_flushes
      );
    $display(
        "PASS: MSHR RV%0d n=%0d cyc=%0d req=%0d fill=%0d mask=%0d kills=%0d/%0d inv=%0d flush=%0d",
        Xlen, Entries, cycles, accepted_requests, accepted_fills, masked_fills,
        invalidated_selected, killed_drain_beats, simultaneous_last_invalidation,
        global_live_flushes);
    $finish;
  end
endmodule

// ---- tb_mshr_ioq ----
module tb_mshr_ioq #(
    parameter bit Mmu = 0
);
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  task automatic await_load(input logic [XLEN-1:0] addr);
    for (int n = 0; n < 30 && !exu_lsu.rvalid; n++) tick(1);
    if (!exu_lsu.rvalid || exu_lsu.raddr != addr)
      $fatal(
          1,
          "wrong replay/next load: expected=%h valid=%b actual=%h wait=%b",
          addr,
          exu_lsu.rvalid,
          exu_lsu.raddr,
          dut.ioq_miss_wait
      );
    check(exu_lsu.rcontext.mmu_en == Mmu, "replay lost its translation context");
  endtask
  task automatic check_rewind_reuse;
    cancel_head = 3;
    cancel_owner = 4;
    dispatch[0].dest = 5;
    dispatch[0].op1 = XLEN'('h80000300);
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    await_load(XLEN'('h80000300));
    cancel_pending = 1;
    #1;
    check(lsu_younger_busy, "rewind crossed a held younger request");
    exu_lsu.rmiss = 1;
    tick(1);
    exu_lsu.rmiss = 0;
    check(dut.ioq_miss_wait[0] && !lsu_younger_busy, "parked miss blocked rewind");
    cancel_valid = 1;
    tick(1);
    cancel_valid = 0;
    cancel_pending = 0;
    check(dut.ioq_valid == 0 && dut.ioq_miss_wait == 0 && dut.ioq_tail_a == 0,
          "rewind retained a waiter or skipped its freed slot");

    // Reuse the very same slot with an unresolved base and a different ROB owner.
    dispatch[0].dest = 6;
    dispatch[0].pr1 = 9;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    exu_lsu.miss_wake = 1;
    exu_lsu.rdata = '1;
    tick(1);
    exu_lsu.miss_wake = 0;
    tick(2);
    check(
        dut.ioq_valid[0] && dut.ioq_dest[0] == 6 && !exu_lsu.rvalid
          && !dut.ioq_complete[0] && !exu_ioq_bcast.valid,
        "late refill woke an unresolved operand or completed the replacement");

    exu_rou = '0;
    exu_rou.valid = 1;
    exu_rou.prd = 9;
    exu_rou.result = XLEN'('h80000400);
    tick(1);
    exu_rou.valid = 0;
    await_load(XLEN'('h80000400));
    exu_lsu.rmiss = 1;
    tick(1);
    exu_lsu.rmiss = 0;
    check(dut.ioq_miss_wait[0] && !dut.ioq_complete[0], "replacement did not park");
    exu_lsu.miss_wake = 1;
    tick(1);
    exu_lsu.miss_wake = 0;
    await_load(XLEN'('h80000400));
    check(!dut.ioq_complete[0] && !exu_ioq_bcast.valid, "unowned replay data published");
    exu_lsu.rready = 1;
    exu_lsu.rdata = 42;
    #1;
    if (!exu_ioq_bcast.valid) tick(1);
    check(exu_ioq_bcast.valid && exu_ioq_bcast.dest == 6 && exu_ioq_bcast.result == 42,
          "replacement completion carried a stale owner or payload");
    tick(1);
    exu_lsu.rready = 0;
  endtask

  initial begin
    init_ioq_inputs(1);
    tick(3);
    reset=0;
    csr_bcast.dmmu_en = Mmu;
    cmu_bcast.rob_head=3;
    for (int i = 0; i < 2; i++) begin
      dispatch[i]='0;
      dispatch[i].uop.execute.memory.load=1;
      dispatch[i].uop.execute.int_op.alu=`RAPT_ALU_LW__;
      dispatch[i].op1=XLEN'('h80000000) + (XLEN'(i)<<8);
      dispatch[i].prd=rapt_pkg::phys_reg_t'(10+i);
      dispatch[i].uop.rd=5'(10+i);
      dispatch[i].dest=rapt_pkg::rob_index_t'(3+i);
      disp.accept[i]=1;
    end
    tick(1);
    disp.accept[0]=0;
    disp.accept[1]=0;
    await_load(XLEN'('h80000000));
    exu_lsu.rmiss = 1;
    tick(1);
    exu_lsu.rmiss = 0;
    check(!dut.ioq_complete[0] && !dut.ioq_needs_ordered[0], "miss completed or ordered load");
    await_load(XLEN'('h80000100));
    exu_lsu.rmiss = 1;
    tick(1);
    exu_lsu.rmiss = 0;
    tick(5);
    check(!exu_lsu.rvalid && dut.ioq_miss_wait[1:0] == 2'b11,
          "sleeping loads retried without refill wake");
    exu_lsu.miss_wake = 1;
    tick(1);
    exu_lsu.miss_wake = 0;
    await_load(XLEN'('h80000000));
    // A different MSHR can finish on the same cycle this request is parked.
    exu_lsu.rmiss=1;
    exu_lsu.miss_wake=1;
    tick(1);
    exu_lsu.rmiss=0;
    exu_lsu.miss_wake=0;
    check(!dut.ioq_miss_wait[0], "same-cycle wake lost");
    // The released owner is excluded from same-edge selection. The other
    // woken load can occupy the stage immediately, then the older retries.
    await_load(XLEN'('h80000100));
    exu_lsu.rready=1;
    exu_lsu.rdata=13;
    tick(1);
    exu_lsu.rready = 0;
    check(exu_lsu.rvalid, "response inserted an unnecessary request bubble");
    await_load(XLEN'('h80000000));
    exu_lsu.rready=1;
    exu_lsu.rdata=12;
    tick(1);
    exu_lsu.rready = 0;
    for (int n = 0; n < 30 && dut.ioq_valid != 0; n++) tick(1);
    check(dut.ioq_valid == 0, "replays failed to retire");
    cmu_bcast.flush_pipe = 1;
    tick(1);
    cmu_bcast.flush_pipe = 0;
    check(dut.ioq_miss_wait == 0, "flush retained waiters");
    check_rewind_reuse();
    $display("PASS: IOQ MSHR RV%0d release, younger progress, replay, simultaneous wake, flush",
             XLEN);
    $finish;
  end
endmodule
