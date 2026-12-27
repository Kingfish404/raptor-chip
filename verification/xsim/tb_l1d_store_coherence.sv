`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// ---- tb_l1d_store_contract ----
// ---- tb_l1d_store_coherence ----

module tb_l1d_store_coherence #(
    parameter bit WriteBack = 1'b0,
    parameter bit TargetedCoherence = `RAPT_L1D_TARGETED_COHERENCE,
    parameter bit LineRefill = 1'b0
);
  // public probe inputs for writeback/load handoff coverage.
  logic probe_valid = 0;
  logic [`RAPT_XLEN-1:0] probe_addr = '0;
  logic coherent_request = 0, coherent_write = 0;
  logic coherent_ready, writeback_error, writeback_idle;
  logic writeback_drain = 0;
  logic writeback_cbo = 0, writeback_cbo_invalidate = 0, writeback_cbo_done;
  logic [`RAPT_XLEN-1:6] writeback_block = '0;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [31:0] TestAddr = 32'h8000_0000;
  logic [XLEN-1:0] coherent_addr = XLEN'(TestAddr);
  localparam int ConflictShift = `RAPT_L1D_LEN + `RAPT_L1D_LINE_LEN + $clog2(XLEN / 8);
  localparam int ConflictLines = `RAPT_L1D_N_WAYS + 2;
  localparam int RandomOps = 2000;
  localparam int LineWords = (1 << `RAPT_L1D_LINE_LEN) * (XLEN / 32);
  // Keep distinct cache sets physically distinct in the backing model. The
  // dense-store scenarios reach beyond one 16-byte line in a 16-byte-line preset.
  localparam int BackingWords = (1 << ConflictShift) / 4;
  logic bus_write_pending = 0, bus_write_enable = 1;
  bit merge_stress = 0;
  int merge_fires = 0, merge_allocs = 0;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic bus_rd_pending;
  logic [31:0] bus_rd_addr;
  logic bus_rd_mshr;
  logic [2:0] bus_rd_mshr_id;
  int bus_rd_remaining;
  int bus_rd_delay;
  logic [31:0] mem_word[ConflictLines][BackingWords];
  logic [31:0] expected_word[ConflictLines][4];
  int bus_read_count;
  int configured_seed = 32'h1d5a_2026;
  int rng_state;
  int requested_seed;
  int random_discard;
  int random_loads;
  int random_stores;
  int random_fences;
  int configured_bus_delay_max = 63;
  int requested_bus_delay_max;
  int max_bus_read_delay;
  int random_max_bus_read_delay;

  cmu_bcast_if cmu_bcast ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();

  rapt_l1d #(
      .WriteBack(WriteBack),
      .TargetedCoherence(TargetedCoherence),
      .LineRefill(LineRefill)
  ) dut (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      // exercise a probe while an A load is held.
      .probe_valid_i(probe_valid),
      .probe_addr_i(probe_addr),
      .probe_release_ready_i(1'b1),
      .coherent_request(coherent_request),
      .coherent_addr(coherent_addr),
      .coherent_write(coherent_write),
      .coherent_ready(coherent_ready),
      .writeback_error(writeback_error),
      .writeback_idle(writeback_idle),
      .writeback_drain(writeback_drain),
      .writeback_cbo(writeback_cbo),
      .writeback_cbo_invalidate(writeback_cbo_invalidate),
      .writeback_block(writeback_block),
      .writeback_cbo_done(writeback_cbo_done),
      .clock(clock),
      .cmu_bcast(cmu_bcast),
      .lsu_l1d(lsu_l1d),
      .l1d_bus(l1d_bus),
      .csr_bcast(csr_bcast),
      .pmp_update(pmp_update),
      .exu_l1d(exu_l1d),
      .reset(reset),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `define TB_L1D_WRITE_RESPONSE_MODEL
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_WRITE_RESPONSE_MODEL

  task automatic read_word(input logic [31:0] addr, input logic [31:0] expected);
    begin
      @(negedge clock);
      lsu_l1d.raddr = addr;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = 1'b1;
      for (int wait_cycle = 0; wait_cycle < (merge_stress ? 16384 : 512); wait_cycle++) begin
        #1;
        if (lsu_l1d.rready) begin
          check(!lsu_l1d.trap, "L1D trapped on cacheable word read");
          check(lsu_l1d.rdata[(int'(addr[2:0])&(XLEN/8-1))*8+:32] == expected, $sformatf(
                "word mismatch got=%08x expected=%08x", lsu_l1d.rdata, expected));
          @(posedge clock);
          @(negedge clock);
          lsu_l1d.rvalid = 1'b0;
          tick(2);
          return;
        end
        @(negedge clock);
      end
      fail($sformatf("timed out waiting for read addr=%08x", addr));
    end
  endtask

  task automatic write_store(input logic [31:0] addr, input logic [31:0] data,
                             input logic [7:0] walu, input int settle_cycles);
    bit masked_hit;
    bit resident_ack;
    begin
      masked_hit = 0;
      @(negedge clock);
      lsu_l1d.waddr = addr;
      lsu_l1d.walu = walu;
      lsu_l1d.wzero = 0;
      lsu_l1d.wdata = data;
      lsu_l1d.wvalid = 1'b1;
      for (int wait_cycle = 0; wait_cycle < (WriteBack ? 4096 : 64); wait_cycle++) begin
        #1;
        if (dut.store_accept) begin
          masked_hit = dut.hit_w && dut.cacheable_w && !dut.store_error
              && !dut.wb_hold && !dut.probe_valid_i && !dut.line_clearing
              && !(|dut.fence_clear_set);
        end
        if (lsu_l1d.wready) begin
          resident_ack = dut.resident_store_ack;
          // Resident hits acknowledge at acceptance. Their registered SRAM command
          // becomes visible immediately after that edge.
          if (resident_ack) begin
            @(posedge clock);
            #1;
          end
          if (masked_hit) begin
            check(dut.l1d_update && dut.l1d_valid_u && !dut.l1d_inv_all_ways,
                  "acknowledged store did not issue its masked update");
            check(dut.l1d_strobe_u == (walu[XLEN/8-1:0] << (addr % (XLEN / 8))),
                  "store hit byte enables do not match the address lanes");
          end
          if (!resident_ack) @(posedge clock);
          @(negedge clock);
          lsu_l1d.wvalid = 1'b0;
          tick(settle_cycles);
          return;
        end
        @(negedge clock);
      end
      fail($sformatf(
           "write timeout %08x s=%0d wb=%0d dirty=%b busy=%b v=%b hold=%b local=%b idle=%b rdy=%b",
           addr,
           dut.l1d_state,
           dut.wb_state,
           dut.dirty_any,
           dut.wb_busy,
           dut.wb_valid,
           dut.wb_hold,
           dut.local_store,
           l1d_bus.idle,
           l1d_bus.wready
           ));
    end
  endtask

  // a probe can hold a same-set hit in another way until WB exits.
  task automatic probe_load_resume(input bit same_set, input int word_index);
    logic [31:0] load_addr;
    int idle_cycles;
    bit saw_idle;
    load_addr = TestAddr + (same_set ? (1 << ConflictShift) : LineWords * 4);
    for (int word_idx = 0; word_idx < LineWords; word_idx += XLEN / 32) begin
      write_store(TestAddr + word_idx * 4, XLEN'(32'h1090 + word_idx), {XLEN / 8{1'b1}}, 0);
      write_store(load_addr + word_idx * 4, XLEN'(32'h2050 + word_idx), {XLEN / 8{1'b1}}, 0);
    end
    tick(3);
    @(negedge clock);
    lsu_l1d.raddr = XLEN'(load_addr + word_index * (XLEN / 8));
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    @(posedge clock);
    @(negedge clock);
    check(dut.l1d_state == 1, "probe/load handoff did not enter LD_A");
    probe_addr = XLEN'(TestAddr);
    probe_valid = 1;
    #1;
    check(!lsu_l1d.rready, "probe did not hold the A response");
    idle_cycles = 0;
    saw_idle = 0;
    for (int n = 0; n < 512; n++) begin
      @(negedge clock);
      #1;
      if (dut.wb_state == 0) begin
        if (saw_idle) idle_cycles++;
        saw_idle = 1;
      end
      if (lsu_l1d.rready) begin
        check(!lsu_l1d.trap && lsu_l1d.rdata[31:0] == 32'h2050 + word_index * (XLEN / 32),
              "held A consumed a victim line chunk after writeback");
        check(saw_idle && idle_cycles == (same_set ? 0 : 1),
              "writeback handoff changed the original load response cycle");
        $display("PASS: WB resume XLEN=%0d same_set=%0d word=%0d idle_cycles=%0d", XLEN, same_set,
                 word_index, idle_cycles);
        @(posedge clock);
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        probe_valid = 0;
        tick(3);
        return;
      end
    end
    fail("probe/load handoff timed out");
  endtask

  task automatic write_word(input logic [31:0] addr, input logic [31:0] data);
    write_store(addr, data, `RAPT_SW_WSTRB, 4);
  endtask

  task automatic store_check_drain_policy;
    check(dut.dirty_any && dut.wb_state == 3'd0,
          "bare store-check test needs an idle dirty write-back cache");
    @(negedge clock);
    exu_l1d.valid = 1'b1;
    exu_l1d.mmu_en = 1'b0;
    #1;
    check(!dut.wb_global_request && !dut.wb_hold,
          "bare store address check requested a global dirty-line drain");
    tick(2);
    check(dut.wb_state == 3'd0 && dut.dirty_any,
          "bare store address check started a write-back scan");
    exu_l1d.vaddr = XLEN'(TestAddr);
    exu_l1d.mem_context.asid = '0;
    dut.u_dtlb.valid[tlb_slot(TestAddr >> 12)] = 1'b1;
    dut.u_dtlb.vtags[tlb_slot(TestAddr >> 12)] = $bits(dut.u_dtlb.vtags[0])'(TestAddr >> 12);
    dut.u_dtlb.asids[tlb_slot(TestAddr >> 12)] = '0;
    dut.u_dtlb.ptes[tlb_slot(TestAddr >> 12)] = 7'b1100011;
    dut.u_dtlb.verdicts[tlb_slot(TestAddr >> 12)] = '0;
    exu_l1d.mmu_en = 1'b1;
    #1;
    check(dut.stlb_hit && !dut.wb_global_request && !dut.wb_hold,
          "hot store TLB lookup requested a global dirty-line drain");
    dut.u_dtlb.valid[tlb_slot(TestAddr>>12)] = 1'b0;
    #1;
    check(!dut.wb_global_request && !dut.wb_hold,
          "store TLB miss drained before an actual PTE read");
    exu_l1d.valid = 1'b0;
    exu_l1d.mmu_en = 1'b0;
    lsu_l1d.raddr = XLEN'(TestAddr);
    csr_bcast.dmmu_en = 1'b1;
    dut.u_dtlb.valid[tlb_slot(TestAddr >> 12)] = 1'b1;
    dut.u_dtlb.vtags[tlb_slot(TestAddr >> 12)] = $bits(dut.u_dtlb.vtags[0])'(TestAddr >> 12);
    dut.u_dtlb.asids[tlb_slot(TestAddr >> 12)] = '0;
    dut.u_dtlb.ptes[tlb_slot(TestAddr >> 12)] = 7'b1100011;
    dut.u_dtlb.verdicts[tlb_slot(TestAddr >> 12)] = '0;
    lsu_l1d.rvalid = 1'b1;
    #1;
    check(dut.tlb_hit && !dut.wb_global_request && !dut.wb_hold,
          "hot load TLB lookup requested a global dirty-line drain");
    dut.u_dtlb.valid[tlb_slot(TestAddr>>12)] = 1'b0;
    #1;
    check(!dut.wb_global_request && !dut.wb_hold, $sformatf(
          "load TLB miss drained before PTE read state=%0d hit=%b miss=%b req=%b hold=%b dirty=%b",
          dut.l1d_state,
          dut.tlb_hit,
          dut.load_tlb_miss,
          dut.wb_global_request,
          dut.wb_hold,
          dut.dirty_any
          ));
    lsu_l1d.rvalid = 1'b0;
    csr_bcast.dmmu_en = 1'b0;
  endtask

  task automatic concurrent_partial_store(input logic [4:0] store_mask,
                                          input logic [31:0] expected);
    for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
      if (lsu_l1d.idle && writeback_idle) break;
      tick(1);
    end
    check(lsu_l1d.idle && writeback_idle, "concurrent test did not reach idle");
    @(negedge clock);
    lsu_l1d.raddr = TestAddr;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    lsu_l1d.waddr = TestAddr;
    lsu_l1d.walu = store_mask;
    lsu_l1d.wdata = 32'h7654_abcd;
    lsu_l1d.wvalid = 1;
    #1;
    check(dut.resident_store_ack && lsu_l1d.wready && !l1d_bus.wvalid,
          "concurrent resident store did not acknowledge its local byte update");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
      #1;
      if (lsu_l1d.rready) begin
        check(!lsu_l1d.trap && lsu_l1d.rdata[31:0] == expected,
              "concurrent load lost locally accepted partial store");
        @(posedge clock);
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        tick(2);
        check(!writeback_idle && dut.dirty_any, "dirty hit unexpectedly drained cache");
        tick(512);
        check(!writeback_idle && dut.dirty_any && !l1d_bus.wvalid,
              "idle cache unexpectedly started background writeback");
        writeback_drain = 1;
        for (int drain_cycle = 0; drain_cycle < 4096; drain_cycle++) begin
          if (writeback_idle) break;
          tick(1);
        end
        check(writeback_idle, "explicit writeback drain timed out");
        writeback_drain = 0;
        check(mem_word[0][0] == expected, "concurrent partial store not written back");
        return;
      end
      @(negedge clock);
    end
    fail("concurrent partial store/load timed out");
  endtask

  // Load byte 0 and store byte 1 of a word that is refilled alone. The bus
  // answers the store from cycle respond_at on.
  task automatic word_refill_store(input int load_at, input int store_at, input int respond_at);
    bit load_ack, store_ack;
    bit load_done = 0, store_done = 0;
    @(negedge clock);
    reset = 1;
    init_l1d_inputs();
    tick(5);
    reset = 0;
    tick(2);
    @(negedge clock);
    for (int n = 0; n < 128 && !(load_done && store_done); n++) begin
      if (n == load_at) begin
        lsu_l1d.raddr = XLEN'(TestAddr);
        lsu_l1d.ralu = `RAPT_ALU_LBU_;
        lsu_l1d.rvalid = 1;
      end
      if (n == store_at) begin
        lsu_l1d.waddr = XLEN'(TestAddr + 1);
        lsu_l1d.walu = `RAPT_SB_WSTRB;
        lsu_l1d.wdata = 'h5a;
        lsu_l1d.wvalid = 1;
      end
      bus_write_enable = n >= respond_at;
      #1;
      load_ack = lsu_l1d.rvalid && lsu_l1d.rready;
      store_ack = lsu_l1d.wvalid && lsu_l1d.wready;
      if (load_ack) check(!lsu_l1d.trap && lsu_l1d.rdata[7:0] == 8'h44, "wrong byte 0");
      @(posedge clock);
      @(negedge clock);
      if (load_ack) lsu_l1d.rvalid = 0;
      if (store_ack) lsu_l1d.wvalid = 0;
      load_done |= load_ack;
      store_done |= store_ack;
    end
    check(load_done && store_done, "word refill or store timed out");
    bus_write_enable = 1;
    tick(4);
    read_word(TestAddr, 32'h1122_5a44);
  endtask

  // Cold-cache scenarios use explicit block maintenance. Translation fences
  // intentionally retain data now, including dirty ownership during stress.
  task automatic invalidate_backed_lines;
    for (int wait_cycle = 0; wait_cycle < 4096 && !lsu_l1d.idle; wait_cycle++) tick(1);
    check(lsu_l1d.idle, "cache setup has an unfinished refill");
    for (int line_idx = 0; line_idx < ConflictLines; line_idx++) begin
      @(negedge clock);
      writeback_block = (XLEN-6)'((XLEN'(TestAddr) + (XLEN'(line_idx) << ConflictShift)) >> 6);
      writeback_cbo = 1;
      writeback_cbo_invalidate = 1;
      for (int wait_cycle = 0; wait_cycle < 4096 && !writeback_cbo_done; wait_cycle++) tick(1);
      check(writeback_cbo_done, "cold-cache setup block maintenance timed out");
      @(negedge clock);
      writeback_cbo = 0;
      writeback_cbo_invalidate = 0;
      cmu_bcast.cbo_block = writeback_block;
      cmu_bcast.cbo_inval = 1;
      tick(1);
      cmu_bcast.cbo_inval = 0;
      tick(1);
    end
  endtask

  task automatic targeted_writeback_error(input bit store_miss, input bit inject_error,
                                          input bit partial_miss = 0);
    logic [XLEN-1:0] held_addr, held_data;
    logic [31:0] original_word[`RAPT_L1D_N_WAYS];
    bit store_done = 0, read_done = 0;
    @(negedge clock);
    reset = 1;
    init_l1d_inputs();
    coherent_request = 0;
    coherent_write = 0;
    writeback_drain = 0;
    tick(5);
    reset = 0;
    tick(2);
    for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
      original_word[line_idx] = mem_word[line_idx][0];
      read_word(TestAddr + (line_idx << ConflictShift), original_word[line_idx]);
    end
    for (int wait_cycle = 0; wait_cycle < 4096 && !lsu_l1d.idle; wait_cycle++) tick(1);
    check(lsu_l1d.idle, "target error setup refill did not finish");
    for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
      write_word(TestAddr + (line_idx << ConflictShift), ~original_word[line_idx]);
    end
    @(negedge clock);
    bus_write_enable = 0;
    if (partial_miss) begin
      lsu_l1d.waddr = TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift);
      lsu_l1d.walu = 8'h01;
      lsu_l1d.wdata = 8'hab;
      lsu_l1d.wvalid = 1;
      #1;
      if (dut.MergeStores) begin
        // Answered without any write; its bytes wait for the refill to install.
        for (int n = 0; n < 64 && !lsu_l1d.wready; n++) begin
          check(!l1d_bus.wvalid, "partial miss reached the bus");
          tick(1);
        end
        check(lsu_l1d.wready && !lsu_l1d.werr, "partial miss was not answered by its MSHR");
        @(posedge clock);
        @(negedge clock);
        lsu_l1d.wvalid = 0;
        bus_write_enable = 1;
        begin
          automatic logic [31:0] merged = mem_word[`RAPT_L1D_N_WAYS][0];
          merged[7:0] = 8'hab;
          read_word(TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift), merged);
        end
        for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
          if (mem_word[line_idx][0] == original_word[line_idx])
            read_word(TestAddr + (line_idx << ConflictShift), ~original_word[line_idx]);
        end
        $display("PASS: partial miss joins its refill error=%0d XLEN=%0d", inject_error, XLEN);
        return;
      end
      check(l1d_bus.wvalid && l1d_bus.awaddr == lsu_l1d.waddr && !dut.wb_busy,
            "partial miss drained unrelated dirty data");
      l1d_bus.werr = inject_error;
      bus_write_enable = 1;
      #1;
      check(!lsu_l1d.wready, "partial miss bypassed its response register");
      for (int n = 0; n < 16 && !l1d_bus.wready; n++) tick(1);
      check(l1d_bus.wready, "partial miss did not acquire a response owner");
      tick(1);
      check(lsu_l1d.wready && lsu_l1d.werr == inject_error,
            "partial miss response did not reach LSU");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.wvalid = 0;
      l1d_bus.werr = 0;
      tick(4);
      check(dut.dirty_any && !writeback_error, "partial miss lost dirty ownership");
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        check(mem_word[line_idx][0] == original_word[line_idx],
              "partial miss wrote unrelated dirty data back");
        read_word(TestAddr + (line_idx << ConflictShift), ~original_word[line_idx]);
      end
      check(
          mem_word[`RAPT_L1D_N_WAYS][0][7:0]
        == (inject_error ? 8'(32'h1111_1111 * `RAPT_L1D_N_WAYS) : 8'hab),
          "partial miss backing data mismatch");
      $display("PASS: partial miss dirty isolation error=%0d XLEN=%0d", inject_error, XLEN);
      return;
    end
    if (store_miss) begin
      lsu_l1d.waddr = TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift);
      lsu_l1d.walu = 8'({XLEN / 8{1'b1}});
      lsu_l1d.wdata = '1;
      lsu_l1d.wvalid = 1;
    end else begin
      lsu_l1d.raddr = TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift);
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = 1;
    end
    for (int wait_cycle = 0; wait_cycle < 4096 && !l1d_bus.wvalid; wait_cycle++) tick(1);
    check(l1d_bus.wvalid && dut.wb_targeted, "miss did not start targeted writeback");
    held_addr = l1d_bus.awaddr;
    held_data = l1d_bus.wdata;
    repeat (configured_bus_delay_max + LineWords + 32) begin
      @(posedge clock);
      check(l1d_bus.wvalid && l1d_bus.awaddr == held_addr && l1d_bus.wdata == held_data,
            "targeted writeback payload changed under backpressure");
      if (l1d_bus.arvalid)
        check(l1d_bus.araddr / (LineWords * 4) != held_addr / (LineWords * 4),
              "read overtook a writeback to its own physical line");
      if (lsu_l1d.wvalid && lsu_l1d.wready) begin
        check(store_miss && !lsu_l1d.werr, "independent store returned a spurious response");
        store_done = 1;
      end
      if (lsu_l1d.rvalid && lsu_l1d.rready) begin
        check(!store_miss && !lsu_l1d.trap && lsu_l1d.rdata[31:0] == mem_word[`RAPT_L1D_N_WAYS][0],
              "independent refill returned stale data during writeback");
        read_done = 1;
      end
      @(negedge clock);
      if (store_done) lsu_l1d.wvalid = 0;
      if (read_done) lsu_l1d.rvalid = 0;
    end
    if (!dut.L2Inclusive)
      check(store_miss ? store_done : read_done, "independent miss waited for the victim B");
    @(negedge clock);
    if (!inject_error) begin
      coherent_addr = XLEN'(TestAddr + ((`RAPT_L1D_N_WAYS - 1) << ConflictShift));
      coherent_request = 1;
      tick(2);
      check(!coherent_ready, "coherence escaped blocked targeted writeback");
      @(negedge clock);
      bus_write_enable = 1;
      for (int wait_cycle = 0; wait_cycle < 4096 && !coherent_ready; wait_cycle++) tick(1);
      check(coherent_ready && !writeback_error,
            "targeted coherence did not complete after the queued victim");
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        automatic logic [XLEN-1:0] line_addr = XLEN'(TestAddr + (line_idx << ConflictShift));
        if (l1d_bus.iptw_hit && line_addr == coherent_addr) begin
          check(l1d_bus.iptw_data[31:0] == ~original_word[line_idx],
                "forwarded coherent read returned stale data");
        end else if ((!TargetedCoherence && !l1d_bus.iptw_hit) || line_addr == coherent_addr
                     || line_addr == held_addr)
          check(mem_word[line_idx][0] == ~original_word[line_idx],
                "coherence released before its target or queued victim reached memory");
        else
          check(mem_word[line_idx][0] == original_word[line_idx],
                "targeted coherence published unrelated dirty data");
      end
      @(negedge clock);
      coherent_request = 0;
      if (store_miss) begin
        if (!store_done) begin
          tick(1);
          check(lsu_l1d.wready, "store did not resume after coherence drain");
          @(posedge clock);
          @(negedge clock);
          lsu_l1d.wvalid = 0;
        end
        tick(4);
        read_word(TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift), '1);
      end else begin
        lsu_l1d.rvalid = 0;
        read_word(TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift), mem_word[`RAPT_L1D_N_WAYS][0]);
      end
      $display("PASS: targeted coherence upgrade store_miss=%0d XLEN=%0d", store_miss, XLEN);
      return;
    end
    l1d_bus.werr = 1;
    bus_write_enable = 1;
    tick(1);
    @(negedge clock);
    l1d_bus.werr = 0;
    // An error retains the original victim and blocks a fresh request for it.
    lsu_l1d.raddr = held_addr;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    repeat (64) begin
      tick(1);
      check(
          writeback_error && dut.wb_busy && !writeback_idle
            && dut.wb_addr == held_addr && dut.wb_data == held_data,
          "targeted error lost dirty ownership");
      check(!l1d_bus.wvalid && !l1d_bus.arvalid && !lsu_l1d.rready && !lsu_l1d.wready,
            "targeted error retried or completed the blocked miss");
    end
    for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
      check(mem_word[line_idx][0] == original_word[line_idx],
            "failed targeted writeback changed memory");
    end
    $display("PASS: targeted writeback fail-stop store_miss=%0d XLEN=%0d", store_miss, XLEN);
  endtask

  function automatic int backing_line(input logic [31:0] addr);
    return int'((addr - TestAddr) >> ConflictShift);
  endfunction

  function automatic logic [31:0] merge_store(input logic [31:0] old_data,
                                              input logic [31:0] new_data, input logic [4:0] walu,
                                              input logic [1:0] byte_offset);
    logic [3:0] byte_mask;
    logic [31:0] bit_mask;
    begin
      byte_mask = walu[3:0] << byte_offset;
      for (int byte_idx = 0; byte_idx < 4; byte_idx++) begin
        bit_mask[byte_idx*8+:8] = {8{byte_mask[byte_idx]}};
      end
      return (old_data & ~bit_mask) | ((new_data << (byte_offset * 8)) & bit_mask);
    end
  endfunction

  assign l1d_bus.rready = !reset && l1d_bus.arvalid && !bus_rd_pending;
  // Flushes land at any cycle; the bench's held loads simply replay.
  always @(negedge clock) begin
    if (merge_stress) begin
      bus_write_enable = $urandom_range(0, 3) != 0;
      cmu_bcast.flush_pipe = $urandom_range(0, 255) == 0;
    end
  end
  always @(posedge clock) begin
    if (dut.store_mshr_fire) begin
      merge_fires++;
      if (!dut.store_mshr_match) merge_allocs++;
    end
  end
  // Model a bus without posting: acquire an owner before returning B.
  // A nonposted response on the request's first edge is impossible in
  // rapt_bus and can precede a pending refill's final tag installation.
  assign l1d_bus.wready = bus_write_enable && bus_write_pending;
  assign l1d_bus.idle = !bus_write_pending;
  always_ff @(posedge clock) begin
    if (reset) bus_write_pending <= 0;
    else if (l1d_bus.wready) bus_write_pending <= 0;
    else if (l1d_bus.awvalid && l1d_bus.wvalid) bus_write_pending <= 1;
  end

  always_ff @(posedge clock) begin : fake_memory_bus
    if (reset) begin
      for (int line_idx = 0; line_idx < ConflictLines; line_idx++) begin
        for (int word_idx = 0; word_idx < BackingWords; word_idx++) begin
          mem_word[line_idx][word_idx] <= 32'h1111_1111 * line_idx;
        end
      end
      mem_word[0][0] <= 32'h1122_3344;
      mem_word[0][1] <= 32'h5566_7788;
      mem_word[0][2] <= 32'h99aa_bbcc;
      mem_word[0][3] <= 32'hddee_ff00;
      for (int line_idx = 1; line_idx < ConflictLines; line_idx++) begin
        for (int word_idx = 0; word_idx < 4; word_idx++) begin
          mem_word[line_idx][word_idx] <= 32'h1111_1111 * line_idx;
        end
      end
      bus_read_count <= 0;
      bus_rd_pending <= 1'b0;
      bus_rd_addr <= '0;
      bus_rd_mshr <= 1'b0;
      bus_rd_mshr_id <= '0;
      bus_rd_remaining <= 0;
      bus_rd_delay <= 0;
      max_bus_read_delay <= 0;
      l1d_bus.rdata <= '0;
      l1d_bus.rvalid <= 1'b0;
      l1d_bus.rlast <= 1'b1;
      l1d_bus.difftest_skip <= 1'b0;
      l1d_bus.rerr <= 1'b0;
    end else begin
      l1d_bus.rvalid <= 1'b0;
      for (int lane = 0; lane < XLEN / 32; lane++) begin
        l1d_bus.rdata[lane*32+:32] <= mem_word[
            backing_line(bus_rd_addr)][((int'(bus_rd_addr>>2)%BackingWords)&~(XLEN/32-1))+lane];
      end
      l1d_bus.rlast <= 1'b1;
      l1d_bus.difftest_skip <= 1'b0;
      l1d_bus.rerr <= 1'b0;

      if (bus_rd_pending && bus_rd_delay == 0) begin
        l1d_bus.rvalid <= 1'b1;
        l1d_bus.r_mshr <= bus_rd_mshr;
        l1d_bus.r_mshr_id <= bus_rd_mshr_id;
        l1d_bus.rlast <= bus_rd_remaining == 0;
        bus_rd_pending <= bus_rd_remaining != 0;
        if (bus_rd_remaining != 0) begin
          bus_rd_remaining <= bus_rd_remaining - 1;
          bus_rd_addr <= bus_rd_addr + XLEN / 8;
        end
      end else if (bus_rd_pending) begin
        bus_rd_delay <= bus_rd_delay - 1;
      end
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        automatic int selected_bus_read_delay = $urandom_range(0, configured_bus_delay_max);
        check(l1d_bus.araddr >= TestAddr && backing_line(l1d_bus.araddr) < ConflictLines,
              "unexpected read address");
        bus_rd_addr <= l1d_bus.araddr;
        bus_rd_mshr <= l1d_bus.ar_mshr;
        bus_rd_mshr_id <= l1d_bus.ar_mshr_id;
        bus_rd_remaining <= int'(l1d_bus.arlen);
        bus_rd_pending <= 1'b1;
        bus_rd_delay <= selected_bus_read_delay;
        if (selected_bus_read_delay > max_bus_read_delay) begin
          max_bus_read_delay <= selected_bus_read_delay;
        end
        bus_read_count <= bus_read_count + 1;
      end
      if (l1d_bus.wvalid && l1d_bus.wready && !l1d_bus.werr) begin
        check(l1d_bus.awaddr >= TestAddr && backing_line(l1d_bus.awaddr) < ConflictLines,
              "unexpected write address");
        for (int byte_idx = 0; byte_idx < XLEN / 8; byte_idx++) begin
          if (l1d_bus.wstrb[byte_idx]) begin
            mem_word[backing_line(l1d_bus.awaddr)][(int'(l1d_bus.awaddr%(BackingWords*4))+byte_idx)/
                                                   4][((int'(l1d_bus.awaddr[1:0])+byte_idx)%4)*8+:8]
                <= l1d_bus.wdata[byte_idx*8+:8];
          end
        end
      end
    end
  end

  initial begin
    string trace_file;
    if ($test$plusargs("TRACE_WB_B")) begin
      if (!$value$plusargs("WAVE_FILE=%s", trace_file)) trace_file = "/tmp/raptor-l1d-wb-bscan.vcd";
      $dumpfile(trace_file);
      $dumpvars(0, tb_l1d_store_coherence);
    end
    if ($value$plusargs("SEED=%d", requested_seed)) configured_seed = requested_seed;
    if ($value$plusargs("BUS_DELAY_MAX=%d", requested_bus_delay_max)) begin
      configured_bus_delay_max = requested_bus_delay_max;
    end
    rng_state = configured_seed;
    random_discard = $urandom(rng_state);
    init_l1d_inputs();
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.walu = `RAPT_SW_WSTRB;
    lsu_l1d.wzero = 0;
    tick(5);
    reset = 1'b0;
    tick(2);

    // cover each SRAM chunk and the unchanged different-set bubble.
    if ($test$plusargs("MIN_WB_RESUME")) begin
      check(WriteBack && `RAPT_L1D_N_WAYS >= 2, "WB resume needs at least two writeback ways");
      for (int word_idx = 0; word_idx < (1 << `RAPT_L1D_LINE_LEN); word_idx++) begin
        probe_load_resume(1, word_idx);
        probe_load_resume(0, word_idx);
      end
      $display("PASS: probe/writeback load handoff all chunks");
      $finish;
    end

    if ($test$plusargs("MIN_REFILL_STORE")) begin
      logic [31:0] last_word_addr;
      last_word_addr = TestAddr + 4 * (LineWords - 1);
      check(WriteBack && LineRefill, "refill/store race requires WB line refills");
      @(negedge clock);
      lsu_l1d.raddr = XLEN'(TestAddr);
      lsu_l1d.rvalid = 1;
      for (int n = 0; n < 512; n++) begin
        #1;
        if (l1d_bus.rvalid && l1d_bus.rlast) break;
        @(negedge clock);
      end
      check(l1d_bus.rvalid && l1d_bus.rlast, "refill did not reach final beat");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.rvalid = 0;
      check(dut.l1d_update && dut.l1d_state == 0, "final refill installation window was missed");
      lsu_l1d.waddr = XLEN'(last_word_addr);
      lsu_l1d.wdata = 'h6f;
      lsu_l1d.walu = `RAPT_SB_WSTRB;
      lsu_l1d.wvalid = 1;
      #1;
      // The final beat is not yet visible to hit_w. Offering the store now
      // would send a hit as write-through; its B response could then be
      // unable to update the resident copy, leaving a stale clean word.
      check(!dut.hit_w && !l1d_bus.wvalid, "store offered before final tag installation");
      for (int n = 0; n < 32 && !lsu_l1d.wready; n++) begin
        check(!l1d_bus.wvalid, "refill-adjacent hit store went to the bus");
        tick(1);
      end
      check(lsu_l1d.wready, "refill-adjacent store did not complete");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.wvalid = 0;
      tick(2);
      read_word(last_word_addr, LineWords == 4 ? 32'hddee_ff6f : 32'h0000_006f);
      writeback_drain = 1'b1;
      for (int n = 0; n < 4096 && !writeback_idle; n++) tick(1);
      check(writeback_idle, "refill-adjacent store writeback timed out");
      writeback_drain = 1'b0;
      check(mem_word[0][LineWords-1][7:0] == 8'h6f, "store did not reach backing memory");
      $display("PASS: final refill beat followed by byte store XLEN=%0d", XLEN);
      $finish;
    end

    // A refilled word must contain every store that the bus has answered.
    if ($test$plusargs("MIN_WORD_STORE")) begin
      check(!LineRefill, "word refill/store race requires word refills");
      for (int gap = -8; gap < 8; gap++) begin
        for (int respond_at = 0; respond_at < 16; respond_at++) begin
          word_refill_store(gap < 0 ? -gap : 0, gap < 0 ? 0 : gap, respond_at);
        end
      end
      $display("PASS: word refill against byte store XLEN=%0d WB=%0d", XLEN, WriteBack);
      $finish;
    end

    if ($test$plusargs("MIN_WB_B")) begin
      check(WriteBack && XLEN == 64, "minimal writeback B payload requires RV64 WB");
      write_store(TestAddr + 16, 32'd9, 8'hff, 0);
      write_store(TestAddr + 64 + 16, 32'd5, 8'hff, 0);
      write_store(TestAddr + 128 + 16, 32'd3, 8'hff, 0);
      tick(2);
      writeback_drain = 1'b1;
      for (int scan_cycle = 0; scan_cycle < 4096; scan_cycle++) begin
        @(negedge clock);
        if (dut.wb_state == 3'd1 && dut.wb_set == 1) break;
      end
      check(dut.wb_state == 3'd1 && dut.wb_set == 1,
            "minimal payload did not reach writeback scan of set 1");
      lsu_l1d.raddr_b = TestAddr + 16;
      lsu_l1d.ralu_b = `RAPT_ALU_LW__;
      lsu_l1d.rvalid_b = 1'b1;
      @(posedge clock);
      @(negedge clock);
      #1;
      check(!lsu_l1d.rready_b, "minimal payload: B load consumed writeback-owned SRAM data");
      lsu_l1d.rvalid_b = 1'b0;
      for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
      check(writeback_idle, "minimal payload: writeback drain timed out");
      writeback_drain = 1'b0;
      @(negedge clock);
      lsu_l1d.rvalid_b = 1'b1;
      for (int b_cycle = 0; b_cycle < 16; b_cycle++) begin
        #1;
        if (lsu_l1d.rready_b) begin
          check(lsu_l1d.rdata_b[31:0] == 32'd9,
                "minimal payload: B load returned wrong value after writeback");
          break;
        end
        @(negedge clock);
      end
      check(lsu_l1d.rready_b, "minimal payload: B load did not recover after writeback");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.rvalid_b = 1'b0;
      $display("PASS: minimal writeback B contention XLEN=%0d", XLEN);
      $finish;
    end

    read_word(TestAddr + 32'd4, 32'h5566_7788);
    read_word(TestAddr, 32'h1122_3344);
    read_word(TestAddr + 32'd8, 32'h99aa_bbcc);
    read_word(TestAddr + 32'd4, 32'h5566_7788);
    write_word(TestAddr, 32'ha5c3_5a3c);
    if (WriteBack) store_check_drain_policy();
    read_word(TestAddr, 32'ha5c3_5a3c);
    read_word(TestAddr + 32'd4, 32'h5566_7788);
    read_word(TestAddr + 32'd8, 32'h99aa_bbcc);

    // Linux SLUB regression: a full freelist-pointer update followed
    // immediately by a partial store must not merge the old bit-30 value
    // back into the cached word.
    write_word(TestAddr, 32'h84aa_4680);
    write_store(TestAddr, 32'hc4aa_4680, `RAPT_SW_WSTRB, 0);
    write_store(TestAddr, 32'h0000_0081, `RAPT_SB_WSTRB, 4);
    read_word(TestAddr, 32'hc4aa_4681);

    write_word(TestAddr, 32'h84aa_4680);
    write_store(TestAddr, 32'hc4aa_4680, `RAPT_SW_WSTRB, 0);
    write_store(TestAddr, 32'h0000_beef, `RAPT_SH_WSTRB, 4);
    read_word(TestAddr, 32'hc4aa_beef);

    // Consecutive partial stores must preserve both writes in the same word.
    write_word(TestAddr, 32'hc4aa_4680);
    write_store(TestAddr, 32'h0000_0081, `RAPT_SB_WSTRB, 0);
    write_store(TestAddr + 32'd2, 32'h0000_beef, `RAPT_SH_WSTRB, 4);
    read_word(TestAddr, 32'hbeef_4681);

    // A SLUB object's embedded next-pointer is a full word at cache->offset.
    // Force the line out through more than Ways same-set conflicts, then require the
    // pointer to be refilled from backing memory without losing bit 30.
    cmu_bcast.fence_time = 1'b1;
    tick(1);
    cmu_bcast.fence_time = 1'b0;
    tick(1);
    write_word(TestAddr + 32'd8, 32'hc4aa_4680);
    for (int line_idx = 1; line_idx < ConflictLines; line_idx++)
    read_word(TestAddr + (line_idx << ConflictShift) + 32'd8, 32'h1111_1111 * line_idx);
    begin
      automatic int reads_before_refill = bus_read_count;
      read_word(TestAddr + 32'd8, 32'hc4aa_4680);
      check(bus_read_count > reads_before_refill,
            "SLUB pointer line was not evicted by same-set conflict pressure");
    end

    random_loads = 0;
    random_stores = 0;
    random_fences = 0;
    cmu_bcast.fence_time = 1'b1;
    tick(1);
    cmu_bcast.fence_time = 1'b0;
    tick(1);
    for (int line_idx = 0; line_idx < ConflictLines; line_idx++) begin
      for (int word_idx = 0; word_idx < 4; word_idx++) begin
        automatic
        logic [31:0]
        init_data = 32'hc000_0000 | (line_idx << 12) | (word_idx << 4) | line_idx;
        expected_word[line_idx][word_idx] = init_data;
        write_word(TestAddr + (line_idx << ConflictShift) + (word_idx << 2), init_data);
      end
    end

    // Stress the store-miss path: replayable loads, flushes between operations,
    // a stalling write channel, and memory compared word by word after drains.
    merge_stress = $test$plusargs("STORE_MERGE_STRESS");
    lsu_l1d.replay_allowed = merge_stress;
    for (int operation = 0; operation < RandomOps; operation++) begin
      automatic int line_idx = $urandom_range(0, ConflictLines - 1);
      automatic int word_idx = $urandom_range(0, 3);
      automatic int op_kind = $urandom_range(0, 4);
      automatic logic [31:0] word_addr = TestAddr + (line_idx << ConflictShift) + (word_idx << 2);
      automatic logic [31:0] store_data = $urandom | 32'h4000_0000;
      automatic logic [1:0] byte_offset;
      automatic logic [4:0] store_alu;

      if (operation != 0 && (operation % 97) == 0) begin
        cmu_bcast.fence_time = 1'b1;
        tick(1);
        cmu_bcast.fence_time = 1'b0;
        tick(1);
        random_fences++;
      end
      if (merge_stress && (operation % 23) == 22) begin
        // A block operation and a coherent read both follow any store bytes
        // still in a refill buffer: the target's memory must be current after.
        automatic logic [31:0] line_addr = TestAddr + (line_idx << ConflictShift);
        automatic bit iptw_forwarded = 1'b0;
        automatic logic [31:0] iptw_word = '0;
        if ($urandom_range(0, 1) == 0) begin
          @(negedge clock);
          writeback_block = (XLEN'(line_addr) >> 6);
          writeback_cbo_invalidate = $urandom_range(0, 1) == 0;
          writeback_cbo = 1'b1;
          for (int n = 0; n < 8192 && !writeback_cbo_done; n++) tick(1);
          check(writeback_cbo_done, "stress block operation timed out");
          for (int n = 0; n < 8192 && !writeback_idle && dut.wb_busy; n++) tick(1);
          @(negedge clock);
          writeback_cbo = 1'b0;
          writeback_cbo_invalidate = 1'b0;
        end else begin
          @(negedge clock);
          coherent_addr = XLEN'(line_addr);
          coherent_request = 1'b1;
          for (int n = 0; n < 8192 && !coherent_ready; n++) tick(1);
          check(coherent_ready, "stress coherent read timed out");
          iptw_forwarded = l1d_bus.iptw_hit;
          iptw_word = l1d_bus.iptw_data[31:0];
          @(negedge clock);
          coherent_request = 1'b0;
        end
        for (int n = 0; n < 8192 && dut.wb_busy; n++) tick(1);
        if (iptw_forwarded) begin
          check(iptw_word == expected_word[line_idx][0], $sformatf(
                "forwarded coherent read line=%0d data=%08x expected=%08x",
                line_idx,
                iptw_word,
                expected_word[line_idx][0]
                ));
        end else begin
          for (int word = 0; word < 4; word++) begin
            check(mem_word[line_idx][word] == expected_word[line_idx][word], $sformatf(
                  "operation left line=%0d word=%0d mem=%08x expected=%08x",
                  line_idx,
                  word,
                  mem_word[line_idx][word],
                  expected_word[line_idx][word]
                  ));
          end
        end
      end
      if (merge_stress && (operation % 61) == 60) begin
        writeback_drain = 1'b1;
        for (int n = 0; n < 8192 && !writeback_idle; n++) tick(1);
        check(writeback_idle, "stress drain timed out");
        writeback_drain = 1'b0;
        for (int line = 0; line < ConflictLines; line++) begin
          for (int word = 0; word < 4; word++) begin
            check(mem_word[line][word] == expected_word[line][word], $sformatf(
                  "drain left line=%0d word=%0d mem=%08x expected=%08x",
                  line,
                  word,
                  mem_word[line][word],
                  expected_word[line][word]
                  ));
          end
        end
      end

      if (op_kind == 0 || op_kind == 4) begin
        read_word(word_addr, expected_word[line_idx][word_idx]);
        random_loads++;
      end else begin
        // A full XLEN store allocates in place without a read. In RV64 the
        // bench's word and byte stores cannot reach that path otherwise.
        if (merge_stress && XLEN == 64 && op_kind == 1 && $urandom_range(0, 1) == 0) begin
          automatic int base = word_idx & ~1;
          automatic logic [63:0] wide = {$urandom | 32'h4000_0000, store_data};
          write_store(TestAddr + (line_idx << ConflictShift) + (base << 2), 32'(wide), 8'hff, 0);
          // write_store drives only the low word of its 32-bit data argument.
          expected_word[line_idx][base] = 32'(wide);
          expected_word[line_idx][base+1] = 32'b0;
          random_stores++;
          continue;
        end
        case (op_kind)
          1: begin
            byte_offset = 2'd0;
            store_alu = `RAPT_SW_WSTRB;
          end
          2: begin
            byte_offset = $urandom_range(0, 3);
            store_alu = `RAPT_SB_WSTRB;
          end
          default: begin
            byte_offset = $urandom_range(0, 1) ? 2'd2 : 2'd0;
            store_alu = `RAPT_SH_WSTRB;
          end
        endcase
        write_store(word_addr + byte_offset, store_data, store_alu, 0);
        expected_word[line_idx][word_idx] =
            merge_store(expected_word[line_idx][word_idx], store_data, store_alu, byte_offset);
        // Under stress, later stores can join the refill this one started.
        if (!merge_stress || $urandom_range(0, 1) == 0)
          read_word(word_addr, expected_word[line_idx][word_idx]);
        random_stores++;
      end
    end

    if (merge_stress) begin
      lsu_l1d.replay_allowed = 1'b0;
      merge_stress = 0;
      cmu_bcast.flush_pipe = 1'b0;
      bus_write_enable = 1'b1;
      writeback_drain = 1'b1;
      for (int n = 0; n < 8192 && !writeback_idle; n++) tick(1);
      check(writeback_idle, "final stress drain timed out");
      for (int line = 0; line < ConflictLines; line++) begin
        for (int word = 0; word < 4; word++) begin
          check(mem_word[line][word] == expected_word[line][word], "final drain lost a store");
        end
      end
      if (dut.MergeStores) check(merge_fires > 100, "stress did not exercise store merging");
      $display("PASS: L1D merge stress seed=%0d fires=%0d allocs=%0d", configured_seed,
               merge_fires, merge_allocs);
      $finish;
    end
    check(random_loads > 500, "insufficient randomized L1D load coverage");
    check(random_stores > 1000, "insufficient randomized L1D store coverage");
    check(random_fences > 10, "insufficient randomized L1D fence coverage");
    random_max_bus_read_delay = max_bus_read_delay;
    check(max_bus_read_delay >= configured_bus_delay_max - 3,
          "insufficient long-latency L1D response coverage");

    if (WriteBack) begin
      int written_lines;
      logic [31:0] original_word[`RAPT_L1D_N_WAYS];
      writeback_drain = 1;
      for (int drain_cycle = 0; drain_cycle < 4096; drain_cycle++) begin
        if (writeback_idle) break;
        tick(1);
      end
      check(writeback_idle, "initial writeback drain timed out");
      writeback_drain = 0;
      invalidate_backed_lines();
      tick(512);
      if (LineRefill) begin
        @(negedge clock);
        lsu_l1d.raddr = TestAddr;
        lsu_l1d.ralu = `RAPT_ALU_LW__;
        lsu_l1d.rvalid = 1;
        for (int wait_cycle = 0; wait_cycle < 512; wait_cycle++) begin
          #1;
          if (l1d_bus.arvalid) break;
          @(negedge clock);
        end
        check(l1d_bus.arvalid, "overlap load did not reach refill request");
        lsu_l1d.waddr = TestAddr;
        lsu_l1d.walu = 8'({XLEN / 8{1'b1}});
        lsu_l1d.wdata = XLEN'({expected_word[0][1], expected_word[0][0]});
        lsu_l1d.wvalid = 1;
        for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
          #1;
          check(!lsu_l1d.wready, "overlap store completed before load");
          if (lsu_l1d.rready) break;
          @(negedge clock);
        end
        check(lsu_l1d.rready && !lsu_l1d.trap, "local store blocked refill");
        check(lsu_l1d.rdata[31:0] == expected_word[0][0], "overlap load data mismatch");
        @(posedge clock);
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
          #1;
          if (lsu_l1d.wready) break;
          @(negedge clock);
        end
        check(lsu_l1d.wready && !l1d_bus.wvalid, "overlap store did not complete locally");
        @(posedge clock);
        @(negedge clock);
        lsu_l1d.wvalid = 0;
        tick(4);
        read_word(TestAddr, expected_word[0][0]);
        writeback_drain = 1;
        for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
        check(writeback_idle, "overlap cleanup drain timed out");
        writeback_drain = 0;
        invalidate_backed_lines();
        tick(512);
        $display("PASS: local store overlaps pending line refill XLEN=%0d", XLEN);
      end
      @(negedge clock);
      lsu_l1d.waddr = TestAddr;
      lsu_l1d.walu = 8'({XLEN / 8{1'b1}});
      lsu_l1d.wdata = XLEN'(64'h7654_3210_abcd_1234);
      lsu_l1d.wvalid = 1;
      #1;
      check(!lsu_l1d.wready, "cold store bypassed its response register");
      tick(1);
      check(lsu_l1d.wready && !l1d_bus.wvalid, "cold full-word store was not allocated locally");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.wvalid = 0;
      tick(4);
      check(mem_word[0][0] == expected_word[0][0], "cold full-word store wrote through");
      expected_word[0][0] = 32'habcd_1234;
      if (XLEN == 64) expected_word[0][1] = 32'h7654_3210;
      read_word(TestAddr, expected_word[0][0]);
      if (XLEN == 64) read_word(TestAddr + 4, expected_word[0][1]);
      begin
        logic [31:0] backing_before;
        backing_before = mem_word[0][0];
        read_word(TestAddr + XLEN / 8, expected_word[0][XLEN/32]);
        if (!LineRefill) begin
          check(dut.dirty_any && !writeback_idle && mem_word[0][0] == backing_before,
                "same-tag word refill unnecessarily drained dirty data");
        end
        read_word(TestAddr, expected_word[0][0]);
      end
      writeback_drain = 1;
      for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
      check(writeback_idle && mem_word[0][0] == expected_word[0][0],
            "cold allocation drain lost low word");
      if (XLEN == 64)
        check(mem_word[0][1] == expected_word[0][1], "cold allocation drain lost high word");
      writeback_drain = 0;
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        read_word(TestAddr + (line_idx << ConflictShift), expected_word[line_idx][0]);
      end
      for (int wait_cycle = 0; wait_cycle < 4096 && !lsu_l1d.idle; wait_cycle++) tick(1);
      check(lsu_l1d.idle, "victim setup refill did not finish");
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        original_word[line_idx] = mem_word[line_idx][0];
        expected_word[line_idx][0] = ~original_word[line_idx];
        write_word(TestAddr + (line_idx << ConflictShift), expected_word[line_idx][0]);
        check(mem_word[line_idx][0] == original_word[line_idx],
              "resident store unexpectedly reached memory");
      end
      read_word(TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift), expected_word[`RAPT_L1D_N_WAYS][0]);
      written_lines = 0;
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        if (mem_word[line_idx][0] == expected_word[line_idx][0]) written_lines++;
        else
          check(mem_word[line_idx][0] == original_word[line_idx],
                "victim writeback corrupted unrelated backing word");
      end
      check(written_lines == 1, "load miss did not write exactly one dirty victim");
      if (`RAPT_L1D_N_WAYS > 1)
        check(dut.dirty_any && !writeback_idle, "victim drain cleaned unrelated dirty lines");
      writeback_drain = 1;
      for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
      check(writeback_idle, "post-victim explicit drain timed out");
      writeback_drain = 0;
      invalidate_backed_lines();
      tick(512);
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        read_word(TestAddr + (line_idx << ConflictShift), expected_word[line_idx][0]);
      end
      for (int wait_cycle = 0; wait_cycle < 4096 && !lsu_l1d.idle; wait_cycle++) tick(1);
      check(lsu_l1d.idle, "store victim setup refill did not finish");
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        original_word[line_idx] = mem_word[line_idx][0];
        expected_word[line_idx][0] = ~original_word[line_idx];
        write_word(TestAddr + (line_idx << ConflictShift), expected_word[line_idx][0]);
      end
      @(negedge clock);
      lsu_l1d.waddr = TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift);
      lsu_l1d.walu = 8'({XLEN / 8{1'b1}});
      lsu_l1d.wdata = XLEN'(64'h1020_3040_5060_7080);
      lsu_l1d.wvalid = 1;
      for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
        #1;
        if (lsu_l1d.wready) break;
        @(negedge clock);
      end
      check(lsu_l1d.wready && !l1d_bus.wvalid, "store victim did not resume local allocation");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.wvalid = 0;
      tick(4);
      written_lines = 0;
      for (int line_idx = 0; line_idx < `RAPT_L1D_N_WAYS; line_idx++) begin
        if (mem_word[line_idx][0] == expected_word[line_idx][0]) written_lines++;
        else
          check(mem_word[line_idx][0] == original_word[line_idx],
                "store victim corrupted unrelated backing word");
      end
      check(written_lines == 1, "store miss did not write exactly one dirty victim");
      check(mem_word[`RAPT_L1D_N_WAYS][0] == expected_word[`RAPT_L1D_N_WAYS][0],
            "store victim allocation wrote new data through");
      expected_word[`RAPT_L1D_N_WAYS][0] = 32'h5060_7080;
      if (XLEN == 64) expected_word[`RAPT_L1D_N_WAYS][1] = 32'h1020_3040;
      read_word(TestAddr + (`RAPT_L1D_N_WAYS << ConflictShift), expected_word[`RAPT_L1D_N_WAYS][0]);
      writeback_drain = 1;
      for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
      check(writeback_idle, "post-store-victim drain timed out");
      for (int line_idx = 0; line_idx <= `RAPT_L1D_N_WAYS; line_idx++) begin
        check(mem_word[line_idx][0] == expected_word[line_idx][0],
              "store victim sequence lost dirty data");
      end
      if (XLEN == 64)
        check(mem_word[`RAPT_L1D_N_WAYS][1] == expected_word[`RAPT_L1D_N_WAYS][1],
              "store victim sequence lost upper word");
      writeback_drain = 0;
      read_word(TestAddr, expected_word[0][0]);
      expected_word[0][0][7:0] = 8'hcd;
      concurrent_partial_store(`RAPT_SB_WSTRB, expected_word[0][0]);
      expected_word[0][0][15:0] = 16'habcd;
      concurrent_partial_store(`RAPT_SH_WSTRB, expected_word[0][0]);
      if (LineWords > 4) begin
        read_word(TestAddr + 4 * (LineWords - 1), 32'b0);
        write_word(TestAddr + 4 * (LineWords - 1), 32'h5a3c_c3a5);
        read_word(TestAddr + 4 * (LineWords - 1), 32'h5a3c_c3a5);
      end
      // Exercise rapid full-width hits to one word and then several words in
      // the same dirty line. A store miss to each distinct line cannot cover
      // an overwrite lost by the local write-back hit path.
      for (int burst = 0; burst < 4; burst++)
      write_store(TestAddr + 16, 32'(8 + burst), XLEN == 64 ? 8'hff : 8'h0f, 0);
      read_word(TestAddr + 16, 32'd11);
      for (int word_idx = 0; word_idx < 6; word_idx++)
      write_store(TestAddr + 16 + word_idx * (XLEN / 8), 32'(48 + word_idx),
                  XLEN == 64 ? 8'hff : 8'h0f, 0);
      for (int word_idx = 0; word_idx < 6; word_idx++)
      read_word(TestAddr + 16 + word_idx * (XLEN / 8), 32'(48 + word_idx));
      // Match the whole-core failure pattern: 64 same-word stores followed
      // by 64 stores cycling through all eight words of one cache line.
      if (XLEN == 64) begin
        for (int burst = 0; burst < 64; burst++) write_store(TestAddr + 16, 32'd7, 8'hff, 0);
        for (int burst = 0; burst < 64; burst++)
        write_store(TestAddr + 8 * (burst % 8), 32'd7, 8'hff, 0);
        for (int word_idx = 0; word_idx < 8; word_idx++) read_word(TestAddr + 8 * word_idx, 32'd7);
        // SQ keeps wvalid asserted and presents the next committed store
        // immediately after each handshake. Do not insert the gap used by
        // write_store(), which can hide a back-to-back writeback bug.
        @(negedge clock);
        lsu_l1d.wvalid = 1'b1;
        lsu_l1d.wzero = 1'b0;
        lsu_l1d.walu = 8'hff;
        lsu_l1d.wdata = 64'd7;
        for (int burst = 0; burst < 64; burst++) begin
          lsu_l1d.waddr = TestAddr + 8 * (burst % 8);
          for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
            #1;
            if (lsu_l1d.wready) break;
            @(negedge clock);
          end
          check(lsu_l1d.wready, "continuous local store stalled");
          @(posedge clock);
          @(negedge clock);
        end
        lsu_l1d.wvalid = 1'b0;
        for (int word_idx = 0; word_idx < 8; word_idx++) read_word(TestAddr + 8 * word_idx, 32'd7);
        writeback_drain = 1'b1;
        for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
        check(writeback_idle, "dense-line writeback drain timed out");
        writeback_drain = 1'b0;
        invalidate_backed_lines();
        tick(512);
        for (int word_idx = 0; word_idx < 8; word_idx++) begin
          check(mem_word[0][2*word_idx] == 32'd7, "dense-line writeback lost backing data");
          read_word(TestAddr + 8 * word_idx, 32'd7);
        end
        // In the core, the ROB raises drain while older committed SQ stores
        // are still arriving. Change the value so a lost update stays visible.
        writeback_drain = 1'b1;
        @(negedge clock);
        lsu_l1d.wvalid = 1'b1;
        lsu_l1d.wdata = 64'd9;
        for (int burst = 0; burst < 64; burst++) begin
          lsu_l1d.waddr = TestAddr + 8 * (burst % 8);
          for (int wait_cycle = 0; wait_cycle < 4096; wait_cycle++) begin
            #1;
            if (lsu_l1d.wready) break;
            @(negedge clock);
          end
          check(lsu_l1d.wready, "store stalled during writeback drain");
          @(posedge clock);
          @(negedge clock);
        end
        lsu_l1d.wvalid = 1'b0;
        for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
        check(writeback_idle, "overlapped writeback drain timed out");
        writeback_drain = 1'b0;
        invalidate_backed_lines();
        tick(512);
        for (int word_idx = 0; word_idx < 8; word_idx++) begin
          check(mem_word[0][2*word_idx] == 32'd9, "overlapped drain lost backing data");
          read_word(TestAddr + 8 * word_idx, 32'd9);
        end
        expected_word[0][0] = 32'd9;
      end
      read_word(TestAddr, expected_word[0][0]);
      write_store(TestAddr, 32'h0000_005a, `RAPT_SB_WSTRB, 0);
      invalidate_backed_lines();
      tick(512);
      expected_word[0][0][7:0] = 8'h5a;
      read_word(TestAddr, expected_word[0][0]);
      // Establish the backing value explicitly before injecting a B error.
      writeback_drain = 1;
      for (int drain_cycle = 0; drain_cycle < 4096 && !writeback_idle; drain_cycle++) tick(1);
      check(writeback_idle, "write-error setup drain timed out");
      writeback_drain = 0;
      @(negedge clock);
      bus_write_enable = 0;
      write_store(TestAddr, 32'h1234_abcd, `RAPT_SW_WSTRB, 0);
      check(mem_word[0][0] == expected_word[0][0], "dirty store reached memory before B");
      coherent_addr = XLEN'(TestAddr);
      coherent_request = 1;
      writeback_drain = 1;
      cmu_bcast.fence_time = 1;
      tick(1);
      cmu_bcast.fence_time = 0;
      tick(512);
      check(!coherent_ready && !writeback_idle, "drain released before B response");
      check(l1d_bus.wvalid && l1d_bus.wdata[31:0] == 32'h1234_abcd,
            "writeback payload lost under backpressure");
      @(negedge clock);
      l1d_bus.werr = 1;
      bus_write_enable = 1;
      tick(1);
      @(negedge clock);
      l1d_bus.werr = 0;
      tick(512);
      check(writeback_error && !writeback_idle && !coherent_ready,
            "writeback error did not hold maintenance");
      check(dut.wb_busy && !l1d_bus.wvalid && dut.wb_data[31:0] == 32'h1234_abcd,
            "writeback error lost dirty ownership or retried");
      check(mem_word[0][0] == expected_word[0][0], "failed write changed backing memory");
      targeted_writeback_error(0, 1);
      targeted_writeback_error(1, 1);
      targeted_writeback_error(0, 0);
      targeted_writeback_error(1, 0);
      targeted_writeback_error(1, 0, 1);
      targeted_writeback_error(1, 1, 1);
    end

    $write("PASS: L1D coherence random seed=%0d loads=%0d stores=%0d ", configured_seed,
           random_loads, random_stores);
    $display("fences=%0d max_delay=%0d", random_fences, random_max_bus_read_delay);
    $finish;
  end
endmodule
