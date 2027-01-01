`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// Directed RV32/RV64 L1D + DMA/probe coherence regressions covering:
//   1. Non-inclusive MergeStores: uncached MMIO load waiting on !dma_busy_o
//      must drain store_mshr_pending before entering LD_D (no circular deadlock)
//   2. Non-inclusive MergeStores: invalidate_line probe on a store_dirty MSHR
//      must not orphan store_dirty or violate MSHR_STORE_BYTES_LIVE
//   3. Non-inclusive MergeStores: write_precise bus store must wait for an
//      uninstalled MSHR even when wb_capture_ready is low
//   4. Inclusive L2: 1-cycle dma_hold_i gaps must not starve ordinary_reserved_q
//      or a pending local_store hit under continuous loads. With either kind of L2,
//      they must not starve stores or instruction-side walks while both keep coming
//   5. Shared tag port aliasing: a bus store miss completing during
//      wb_probe_mode must not read wb_set's tag and trigger a false hit_w
//   6. Probes that hit every refill of a line must make a younger load read
//      again, but must not starve the oldest load. Without the miss table, the
//      younger load must give its request back each time
module tb_l1d_dma_coherence #(
    parameter bit WriteBack   = 1'b1,
    parameter bit L2Inclusive = 1'b0
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam int BeatBytes = `RAPT_MEM_DATA_W / 8;
  localparam int BeatWords = BeatBytes / Bytes;
  localparam int LineBytes = `RAPT_CACHE_LINE_BYTES;
  localparam int LineWords = LineBytes / Bytes;
  localparam int SetBits = 2;
  localparam int SetCount = 1 << SetBits;
  localparam int TagShift = $clog2(LineBytes) + SetBits;
  localparam logic [XLEN-1:0] BaseRam = XLEN'('h8000_0000);
  localparam logic [XLEN-1:0] MmioAddr = XLEN'('h1000_2000);
  localparam logic [XLEN-1:0] StrideTag = XLEN'(1) << TagShift;
  localparam logic [XLEN-1:0] StrideSet = XLEN'(LineBytes);

  bit clock = 1'b0;
  always #5 clock = ~clock;
  logic reset = 1'b1;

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
  logic writeback_error, writeback_idle, writeback_cbo_done;
  logic writeback_drain = 1'b0;
  logic dma_hold = 1'b0, dma_busy;
  logic probe_valid = 1'b0, probe_ready, probe_window = 1'b0;
  logic [XLEN-1:0] probe_addr = '0;
  logic probe_release_valid, probe_release_ready = 1'b0;
  logic [XLEN-1:0] probe_release_addr, probe_release_data;
  logic release_valid, release_has_data, release_last;
  logic [BeatWords-1:0] release_mask;
  logic [`RAPT_MEM_DATA_W-1:0] release_data;
  logic [XLEN-1:0] release_addr;
  logic release_ready = 1'b1, release_ack = 1'b0;

  rapt_l1d #(
      .WriteBack(WriteBack),
      .DebugPort(1'b1),
      .L2Cache(1'b1),
      .L2Inclusive(L2Inclusive),
      .L2Release(L2Inclusive),
      .L1D_LEN(SetBits),
      .L1D_SIZE(SetCount),
      .L1D_N_WAYS(1)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .coherent_request,
      .coherent_addr,
      .coherent_write,
      .coherent_ready,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .exu_l1d,
      .l1d_bus,
      .dma_hold_i(dma_hold),
      .dma_busy_o(dma_busy),
      .probe_valid_i(probe_valid),
      .probe_addr_i(probe_addr),
      .probe_ready_o(probe_ready),
      .probe_release_valid_o(probe_release_valid),
      .probe_release_addr_o(probe_release_addr),
      .probe_release_data_o(probe_release_data),
      .probe_release_ready_i(probe_release_ready),
      .release_valid_o(release_valid),
      .release_addr_o(release_addr),
      .release_data_o(release_data),
      .release_has_data_o(release_has_data),
      .release_mask_o(release_mask),
      .release_last_o(release_last),
      .release_ready_i(release_ready),
      .release_ack_i(release_ack),
      .probe_window_i(probe_window),
      .writeback_bus_pending_o(),
      .writeback_error,
      .writeback_idle,
      .writeback_drain,
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .writeback_cbo_done,
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0)
  );

  rapt_bus bus_dut (
      .clock,
      .reset,
      .coherent_request,
      .coherent_addr,
      .coherent_write,
      .coherent_ready,
      .cmu_bcast,
      .csr_bcast,
      .l1i_bus,
      .l1d_bus,
      .mem,
      .rd_req_cacheable()
  );

  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  // Minimal controllable downstream memory & parked MMIO responder.
  logic hold_mmio_on_dma_busy = 1'b0;
  logic hold_wr_rsp = 1'b0, stall_w = 1'b0, hold_rd_rsp = 1'b0;
  logic [7:0] ram_version = '0, rd_version_q = '0;
  logic rd_busy = 1'b0, wr_busy = 1'b0;
  logic [XLEN-1:0] rd_addr_q = '0, wr_addr_q = '0;
  logic [3:0] rd_id_q = '0, wr_id_q = '0;
  logic [7:0] rd_rem_q = '0;
  int release_count = 0;
  int probe_rel_beats = 0;
  int mmio_writes = 0;

  logic walk_valid = 1'b0, hold_rd_req = 1'b0;
  logic [XLEN-1:0] walk_addr = '0;
  assign l1i_bus.arvalid = walk_valid;
  assign l1i_bus.araddr = walk_addr;
  assign l1i_bus.ar_ptw = walk_valid;
  assign l1i_bus.arburst = 1'b0;
  assign l1i_bus.rpbmt = 2'b00;
  assign l1i_bus.noallocate = 1'b0;

  assign mem.rd_req_ready = !reset && !rd_busy && !hold_rd_req;
  assign mem.wr_req_ready = !reset && !wr_busy && !stall_w;
  wire mmio_rsp_blocked = hold_mmio_on_dma_busy && (rd_addr_q == MmioAddr) && dma_busy;
  assign mem.rd_rsp_valid = !reset && rd_busy && !mmio_rsp_blocked && !hold_rd_rsp;
  assign mem.rd_rsp_last = rd_rem_q == 8'd0;
  assign mem.rd_rsp_id = rd_id_q;
  assign mem.rd_rsp_error = 1'b0;
  for (genvar lane = 0; lane < BeatWords; lane++) begin : g_read
    wire [XLEN-1:0] addr = (rd_addr_q & ~XLEN'(BeatBytes - 1)) + XLEN'(lane * Bytes);
    assign mem.rd_rsp_data[lane*XLEN+:XLEN] = addr == MmioAddr
        ? XLEN'('h1357_2468) : (addr ^ XLEN'('h0000_55aa) ^ XLEN'({rd_version_q, 16'b0}));
  end
  assign mem.wr_rsp_valid = !reset && wr_busy && !hold_wr_rsp;
  assign mem.wr_rsp_id = wr_id_q;
  assign mem.wr_rsp_error = 1'b0;

  always_ff @(posedge clock) begin
    if (reset) begin
      rd_busy <= 1'b0;
      wr_busy <= 1'b0;
      release_ack <= 1'b0;
      release_count <= 0;
      probe_rel_beats <= 0;
      mmio_writes <= 0;
    end else begin
      release_ack <= release_valid && release_ready && release_last;
      if (release_valid && release_ready && release_last) release_count <= release_count + 1;
      if (probe_release_valid && probe_release_ready) probe_rel_beats <= probe_rel_beats + 1;

      if (mem.rd_req_valid && mem.rd_req_ready) begin
        if (mem.rd_req_len != 0 && (mem.rd_req_len != 8'(LineBytes/BeatBytes-1)
            || mem.rd_req_size != 3'($clog2(
                BeatBytes
            ))))
          $fatal(1, "wrong refill shape");
        rd_busy <= 1'b1;
        rd_addr_q <= mem.rd_req_addr;
        rd_id_q <= mem.rd_req_id;
        rd_rem_q <= mem.rd_req_len;
        rd_version_q <= ram_version;
      end else if (mem.rd_rsp_valid && mem.rd_rsp_ready) begin
        if (rd_rem_q == 8'd0) rd_busy <= 1'b0;
        else begin
          rd_rem_q <= rd_rem_q - 8'd1;
          rd_addr_q <= rd_addr_q + XLEN'(BeatBytes);
        end
      end

      if (mem.wr_req_valid && mem.wr_req_ready) begin
        wr_busy <= !mem.wr_req_line || &mem.wr_req_addr[5:$clog2(BeatBytes)];
        wr_addr_q <= mem.wr_req_addr;
        wr_id_q <= mem.wr_req_id;
        if (mem.wr_req_addr == MmioAddr) mmio_writes <= mmio_writes + 1;
      end else if (mem.wr_rsp_valid && mem.wr_rsp_ready) begin
        wr_busy <= 1'b0;
      end
    end
  end

  task automatic step_reset;
    begin
      reset = 1'b1;
      init_l1d_inputs();
      dma_hold = 1'b0;
      probe_valid = 1'b0;
      probe_window = 1'b0;
      probe_addr = '0;
      probe_release_ready = 1'b0;
      writeback_drain = 1'b0;
      hold_mmio_on_dma_busy = 1'b0;
      hold_wr_rsp = 1'b0;
      hold_rd_rsp = 1'b0;
      ram_version = '0;
      repeat (4) @(posedge clock);
      @(negedge clock);
      reset = 1'b0;
      @(posedge clock);
    end
  endtask

  task automatic do_load(input logic [XLEN-1:0] addr, input int limit,
                         output logic [XLEN-1:0] data);
    int c;
    begin
      @(negedge clock);
      lsu_l1d.rvalid = 1'b1;
      lsu_l1d.raddr = addr;
      lsu_l1d.ralu = (XLEN == 64) ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
      lsu_l1d.ordered = 1'b1;
      lsu_l1d.replay_allowed = 1'b0;
      for (c = 0; c < limit; c++) begin
        @(posedge clock);
        if (lsu_l1d.rready) begin
          data = lsu_l1d.rdata;
          @(negedge clock);
          lsu_l1d.rvalid = 1'b0;
          return;
        end
      end
      $fatal(1, "TIMEOUT do_load(%h) after %0d cycles", addr, limit);
    end
  endtask

  task automatic do_store(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                          input logic [7:0] mask, input bit precise, input int limit);
    int c;
    begin
      @(negedge clock);
      lsu_l1d.wvalid = 1'b1;
      lsu_l1d.waddr = addr;
      lsu_l1d.wdata = data;
      lsu_l1d.walu = mask;
      lsu_l1d.wprecise = precise;
      lsu_l1d.wdebug = precise;
      for (c = 0; c < limit; c++) begin
        @(posedge clock);
        if (lsu_l1d.wready) begin
          @(negedge clock);
          lsu_l1d.wvalid = 1'b0;
          lsu_l1d.wprecise = 1'b0;
          lsu_l1d.wdebug = 1'b0;
          return;
        end
      end
      $fatal(1, "TIMEOUT do_store(%h) after %0d cycles", addr, limit);
    end
  endtask

  task automatic wait_idle(input int limit);
    int c;
    begin
      for (c = 0; c < limit; c++) begin
        @(posedge clock);
        if (lsu_l1d.idle && !rd_busy && !wr_busy) return;
      end
      $fatal(1, "TIMEOUT wait_idle after %0d cycles", limit);
    end
  endtask

  // Bug #1: parked MMIO load waiting on !dma_busy_o must not enter LD_D while
  // store_mshr_pending is asserted.
  task automatic test_mmio_load_drains_store_mshr;
    logic [XLEN-1:0] rdata;
    int c;
    bit saw_store_pending;
    begin
      step_reset();
      hold_mmio_on_dma_busy = 1'b1;
      saw_store_pending = 1'b0;
      do_store(BaseRam + StrideSet, XLEN'('h0000_abcd), 8'h03, 1'b0, 80);
      // Present ordered MMIO load immediately while store MSHR is pending.
      @(negedge clock);
      lsu_l1d.rvalid = 1'b1;
      lsu_l1d.raddr = MmioAddr;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.ordered = 1'b1;
      lsu_l1d.replay_allowed = 1'b0;
      for (c = 0; c < 120; c++) begin
        @(posedge clock);
        if (dut.store_mshr_pending) saw_store_pending = 1'b1;
        if (lsu_l1d.rready) begin
          rdata = lsu_l1d.rdata;
          @(negedge clock);
          lsu_l1d.rvalid = 1'b0;
          break;
        end
      end
      if (c >= 120) $fatal(1, "Bug #1 deadlock: parked MMIO load hung with store_mshr_pending");
      if (!saw_store_pending) $fatal(1, "Bug #1 test did not observe store_mshr_pending");
      if (rdata != XLEN'('h1357_2468)) $fatal(1, "Bug #1 MMIO rdata mismatch: %h", rdata);
      wait_idle(80);
      $display("PASS: RV%0d Bug #1 parked MMIO load drains store_mshr_pending", XLEN);
    end
  endtask

  // Bug #3: probe_valid_i on a store_dirty MSHR must not orphan store_dirty.
  task automatic test_probe_preserves_store_dirty_mshr;
    logic [XLEN-1:0] rdata;
    begin
      step_reset();
      do_store(BaseRam, XLEN'('h0000_beef), 8'h03, 1'b0, 80);
      if (!dut.store_mshr_pending) $fatal(1, "Bug #3 test expected store_mshr_pending");
      @(negedge clock);
      probe_valid = 1'b1;
      probe_window = 1'b1;
      probe_addr = BaseRam;
      probe_release_ready = 1'b1;
      repeat (2) @(posedge clock);
      @(negedge clock);
      probe_valid = 1'b0;
      probe_window = 1'b0;
      wait_idle(120);
      do_load(BaseRam, 80, rdata);
      if (rdata[15:0] != 16'hbeef) $fatal(1, "Bug #3 store bytes lost after probe: got %h", rdata);
      $display("PASS: RV%0d Bug #3 invalidate_line preserves store_dirty MSHR", XLEN);
    end
  endtask

  // Bug #4: bus store miss completing during wb_probe_mode must not read
  // wb_set's tag and trigger a false hit_w (deadlock or stale-byte corruption).
  task automatic test_probe_wb_does_not_alias_bus_store;
    logic [XLEN-1:0] rdata;
    logic [XLEN-1:0] addr_set1_dirty, addr_set0_dirty, addr_set1_alias;
    int c;
    begin
      step_reset();
      addr_set1_dirty = BaseRam + (StrideTag * 2) + StrideSet;
      addr_set0_dirty = BaseRam + StrideTag;
      addr_set1_alias = BaseRam + StrideTag + StrideSet;

      // Dirty set 1 with tag 2, and dirty set 0 with tag 1.
      do_load(addr_set1_dirty, 80, rdata);
      do_store(addr_set1_dirty, XLEN'('h1122_3344), (XLEN == 64) ? 8'hff : 8'h0f, 1'b0, 80);
      do_load(addr_set0_dirty, 80, rdata);
      do_store(addr_set0_dirty, XLEN'('h5566_7788), (XLEN == 64) ? 8'hff : 8'h0f, 1'b0, 80);
      wait_idle(80);

      // Hold bus write response so a store miss to (set 1, tag 1) stays pending.
      hold_wr_rsp = 1'b1;
      @(negedge clock);
      lsu_l1d.wvalid = 1'b1;
      lsu_l1d.waddr = addr_set1_alias;
      lsu_l1d.wdata = XLEN'('haabb_ccdd);
      lsu_l1d.walu = 8'h03;
      lsu_l1d.wprecise = !L2Inclusive;
      lsu_l1d.wdebug = !L2Inclusive;
      for (c = 0; c < 40; c++) begin
        @(posedge clock);
        if (dut.lsu_bus_write_pending_q) break;
      end
      if (!dut.lsu_bus_write_pending_q) $fatal(1, "Bug #4 test store did not pend on bus");

      // Start a dirty DMA probe writeback on set 0 (tag 1 == waddr_tag!).
      @(negedge clock);
      dma_hold = 1'b1;
      probe_valid = 1'b1;
      probe_window = 1'b1;
      probe_addr = addr_set0_dirty;
      probe_release_ready = 1'b0;
      for (c = 0; c < 40; c++) begin
        @(posedge clock);
        if (dut.wb_if.wb_probe_mode && !dut.wb_is_idle) break;
      end
      if (!(dut.wb_if.wb_probe_mode && !dut.wb_is_idle))
        $fatal(1, "Bug #4 test did not enter wb_probe_mode");

      // Complete the bus write while wb_probe_mode is active.
      @(negedge clock);
      hold_wr_rsp = 1'b0;
      for (c = 0; c < 40; c++) begin
        @(posedge clock);
        if (dut.hit_w) $fatal(1, "Bug #4 false hit_w from wb_set aliasing during wb_probe_mode");
        if (lsu_l1d.wready) begin
          @(negedge clock);
          lsu_l1d.wvalid = 1'b0;
          lsu_l1d.wprecise = 1'b0;
          lsu_l1d.wdebug = 1'b0;
          break;
        end
      end
      if (c >= 40) $fatal(1, "Bug #4 bus store did not finish");

      // Drain probe writeback and ensure no l1d_update/wb_blocked deadlock.
      @(negedge clock);
      probe_release_ready = 1'b1;
      for (c = 0; c < 80; c++) begin
        @(posedge clock);
        if (probe_ready) begin
          @(negedge clock);
          dma_hold = 1'b0;
          probe_valid = 1'b0;
          probe_window = 1'b0;
          break;
        end
      end
      if (c >= 80) $fatal(1, "Bug #4 AB-BA deadlock: probe_ready never asserted");
      wait_idle(80);
      do_load(addr_set1_dirty, 80, rdata);
      if (rdata[31:0] != 32'h1122_3344) $fatal(1, "Bug #4 dirty set 1 corrupted: got %h", rdata);
      $display("PASS: RV%0d Bug #4 wb_probe_mode does not alias bus store hit_w (inc=%0d)", XLEN,
               L2Inclusive);
    end
  endtask

  // The hub starts reads of the hart only between two DMA accesses. Instruction
  // fetch always has the next page-table read waiting, the store queue always has
  // the next store that hits. Neither may starve the other.
  task automatic test_stores_and_walks_between_dma;
    logic [XLEN-1:0] rdata;
    int stores, walks, store_wait, walk_wait;
    bit stored, taken, answered;
    begin
      step_reset();
      do_load(BaseRam, 80, rdata);
      wait_idle(80);
      @(negedge clock);
      stores = 0;
      walks = 0;
      store_wait = 0;
      walk_wait = 0;
      walk_valid = 1'b1;
      walk_addr = BaseRam + 4 * StrideTag;
      lsu_l1d.wvalid = 1'b1;
      lsu_l1d.waddr = BaseRam;
      lsu_l1d.walu = (XLEN == 64) ? 8'hff : 8'h0f;
      for (int c = 0; stores < 16 || walks < 16; c++) begin
        lsu_l1d.wdata = XLEN'(stores);
        dma_hold = (c % 8) != 7;
        hold_rd_req = dma_hold;
        @(posedge clock);
        stored = lsu_l1d.wready;
        taken = l1i_bus.rready;
        answered = l1i_bus.ptw_rvalid;
        store_wait = stored ? 0 : store_wait + 1;
        walk_wait = answered ? 0 : walk_wait + 1;
        if (store_wait > 100) $fatal(1, "page walks starve store %0d", stores);
        if (walk_wait > 100) $fatal(1, "stores starve page-table read %0d", walks);
        @(negedge clock);
        if (stored) stores++;
        if (taken) walk_valid = 1'b0;
        if (answered) begin
          walks++;
          walk_valid = 1'b1;
          walk_addr += XLEN'(Bytes);
        end
      end
      lsu_l1d.wvalid = 1'b0;
      walk_valid = 1'b0;
      dma_hold = 1'b0;
      hold_rd_req = 1'b0;
      wait_idle(80);
      do_load(BaseRam, 80, rdata);
      if (rdata != XLEN'(stores - 1)) $fatal(1, "last store lost: got %h", rdata);
      $display("PASS: RV%0d %0d stores and %0d page-table reads between DMA accesses (inc=%0d)",
               XLEN, stores, walks, L2Inclusive);
    end
  endtask

  // Bug #2 & #2b: under inclusive L2, 1-cycle dma_hold_i gaps must not starve
  // ordinary_reserved_q or a waiting local_store hit under continuous loads.
  task automatic test_inclusive_dma_hold_fairness;
    logic [XLEN-1:0] rdata;
    int c;
    int rel_before;
    begin
      step_reset();
      // Fill & dirty set 0 with tag 0, then request writeback_drain while
      // pulsing dma_hold with 1-cycle low windows (1,1,0,1,1,0,...).
      do_load(BaseRam, 80, rdata);
      do_store(BaseRam, XLEN'('hdead_beef), (XLEN == 64) ? 8'hff : 8'h0f, 1'b0, 80);
      wait_idle(80);

      @(negedge clock);
      writeback_drain = 1'b1;
      for (c = 0; c < 120; c++) begin
        @(negedge clock);
        dma_hold = (c % 3) != 2;
        @(posedge clock);
        if (writeback_idle) break;
      end
      @(negedge clock);
      writeback_drain = 1'b0;
      dma_hold = 1'b0;
      if (c >= 120) $fatal(1, "Bug #2 livelock: writeback_drain starved by 1-cycle dma_hold gaps");

      // Bug #2b: continuous load stream + pending local_store hit under
      // periodic 1-cycle !dma_hold windows must not starve local_store.
      do_load(BaseRam, 80, rdata);
      do_load(BaseRam + StrideSet, 80, rdata);
      wait_idle(80);
      rel_before = release_count;
      @(negedge clock);
      lsu_l1d.wvalid = 1'b1;
      lsu_l1d.waddr = BaseRam;
      lsu_l1d.wdata = XLEN'('h0102_0304);
      lsu_l1d.walu = (XLEN == 64) ? 8'hff : 8'h0f;
      lsu_l1d.rvalid = 1'b1;
      lsu_l1d.raddr = BaseRam + StrideTag + StrideSet;
      lsu_l1d.ralu = (XLEN == 64) ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
      lsu_l1d.ordered = 1'b1;
      lsu_l1d.replay_allowed = 1'b0;
      for (c = 0; c < 120; c++) begin
        @(negedge clock);
        dma_hold = (c % 4) != 3;
        @(posedge clock);
        if (lsu_l1d.wready) begin
          @(negedge clock);
          lsu_l1d.wvalid = 1'b0;
          lsu_l1d.rvalid = 1'b0;
          dma_hold = 1'b0;
          break;
        end
      end
      if (c >= 120) $fatal(1, "Bug #2b livelock: local_store starved under dma_hold + loads");
      wait_idle(80);
      $display("PASS: RV%0d Bug #2/#2b inclusive dma_hold fairness (rel=%0d)", XLEN,
               release_count - rel_before);
    end
  endtask

  int load_retries;
  always_ff @(posedge clock) begin
    if (reset) load_retries <= 0;
    else if (lsu_l1d.rvalid && lsu_l1d.rretry) load_retries <= load_retries + 1;
  end

  // Another hart changes the line during each of the first refills, so each of
  // them gets a probe. The oldest load may take the data in flight, a younger
  // load must not. The table of misses is used with miss_table. This test repeats
  // the request itself when a load gives it back.
  task automatic test_probed_refills(input bit oldest, input bit miss_table);
    localparam int Probes = 6;
    logic [XLEN-1:0] expected;
    int refills;
    bit done;
    begin
      step_reset();
      @(negedge clock);
      lsu_l1d.rvalid = 1'b1;
      lsu_l1d.raddr = BaseRam;
      lsu_l1d.ralu = (XLEN == 64) ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
      lsu_l1d.ordered = oldest;
      lsu_l1d.replay_allowed = miss_table;
      hold_rd_rsp = 1'b1;
      done = 1'b0;
      for (refills = 0; !done && refills <= Probes; refills++) begin
        for (int c = 0; !rd_busy; c++) begin
          if (c == 80) $fatal(1, "probed load sends no refill");
          @(negedge clock);
        end
        expected = BaseRam ^ XLEN'('h0000_55aa) ^ XLEN'({rd_version_q, 16'b0});
        if (refills < Probes) begin
          ram_version++;
          probe_valid = 1'b1;
          probe_addr = BaseRam;
          for (int c = 0; !probe_ready; c++) begin
            if (c == 80) $fatal(1, "probe during a refill not answered");
            @(negedge clock);
          end
          probe_valid = 1'b0;
        end
        hold_rd_rsp = 1'b0;
        while (rd_busy) begin
          #1;
          if (lsu_l1d.rready && !done) begin
            done = 1'b1;
            if (lsu_l1d.rdata != expected)
              $fatal(1, "probed load got %h, not %h", lsu_l1d.rdata, expected);
            if (!oldest && refills < Probes)
              $fatal(1, "younger load kept data from before a probe");
          end
          @(posedge clock);
          @(negedge clock);
          if (done) lsu_l1d.rvalid = 1'b0;
        end
        hold_rd_rsp = 1'b1;
      end
      for (int c = 0; !done && c < 8; c++) begin
        #1;
        if (lsu_l1d.rready) begin
          done = 1'b1;
          if (lsu_l1d.rdata != expected) $fatal(1, "probed load got %h", lsu_l1d.rdata);
        end
        @(posedge clock);
        @(negedge clock);
        if (done) lsu_l1d.rvalid = 1'b0;
      end
      hold_rd_rsp = 1'b0;
      if (!done) $fatal(1, "probed load does not complete");
      if (oldest && refills > 2) $fatal(1, "probes starve the oldest load: %0d refills", refills);
      if (load_retries != (oldest || miss_table ? 0 : Probes))
        $fatal(1, "load gives its request back %0d times", load_retries);
      wait_idle(80);
      $display("PASS: RV%0d %0s load with probed refills (miss table %0d): %0d refills", XLEN,
               oldest ? "oldest" : "younger", miss_table, refills);
    end
  endtask

  // A partial store to the high lane precedes the refill. Its low byte
  // must survive without changing any other byte in either lane.
  task automatic test_line_beats;
    logic [XLEN-1:0] data, addr, expected;
    int accepted;
    step_reset();
    do_store(BaseRam + XLEN'(Bytes), XLEN'('hdb), 8'h01, 0, 80);
    for (int word_idx = 0; word_idx < LineWords; word_idx++) begin
      addr = BaseRam + XLEN'(word_idx * Bytes);
      do_load(addr, 80, data);
      expected = addr ^ XLEN'('h55aa);
      if (word_idx == 1) expected[7:0] = 8'hdb;
      if (data != expected) $fatal(1, "word %0d data %h expected %h", word_idx, data, expected);
    end

    for (int word_idx = 0; word_idx < LineWords; word_idx++)
      do_store(BaseRam + XLEN'(word_idx * Bytes), XLEN'(word_idx + 32), XLEN == 64 ? 8'hff : 8'h0f,
               0, 80);
    wait_idle(100);
    accepted = 0;
    @(negedge clock);
    writeback_drain = 1;
    hold_wr_rsp = 1;
    for (int cycle = 0; cycle < 100; cycle++) begin
      @(posedge clock);
      if (mem.wr_req_valid) begin
        if (!mem.wr_req_line || mem.wr_req_addr != BaseRam + XLEN'(accepted*BeatBytes)
            || mem.wr_req_strb != '1 || mem.wr_req_size != 3'($clog2(
                BeatBytes
            )))
          $fatal(1, "writeback beat %0d framing", accepted);
        for (int lane = 0; lane < BeatWords; lane++)
        if (mem.wr_req_data[lane*XLEN+:XLEN] != XLEN'(accepted * BeatWords + lane + 32))
          $fatal(1, "writeback beat %0d lane %0d", accepted, lane);
        if (mem.wr_req_ready) accepted++;
      end
      if (accepted == LineWords / BeatWords) break;
      @(negedge clock);
      stall_w = accepted == 1 && !stall_w;
    end
    if (accepted != LineWords / BeatWords) $fatal(1, "incomplete writeback");
    repeat (4) begin
      @(negedge clock);
      if (!dut.wb_busy || writeback_idle || mem.wr_req_valid)
        $fatal(1, "dirty ownership lost before B");
    end
    hold_wr_rsp = 0;
    wait_idle(100);
    $display("PASS: merged refill, stalled %0d-beat writeback, single B", accepted);
  endtask

  // The bus gives the response of a device store in one cycle. A probe in that
  // cycle must not hide it, or the store is issued to the device a second time.
  task automatic test_probe_keeps_device_store_response;
    int c;
    begin
      step_reset();
      hold_wr_rsp = 1'b1;
      @(negedge clock);
      lsu_l1d.wvalid = 1'b1;
      lsu_l1d.waddr = MmioAddr;
      lsu_l1d.wdata = XLEN'('h0000_005a);
      lsu_l1d.walu = 8'h0f;
      for (c = 0; c < 40; c++) begin
        @(posedge clock);
        if (wr_busy) break;
      end
      if (!wr_busy) $fatal(1, "device store did not reach the bus");

      // Hold the probe from before the response until the store completes.
      @(negedge clock);
      dma_hold = 1'b1;
      probe_valid = 1'b1;
      probe_window = 1'b1;
      probe_addr = BaseRam;
      @(negedge clock);
      hold_wr_rsp = 1'b0;
      for (c = 0; c < 40; c++) begin
        @(posedge clock);
        if (lsu_l1d.wready) break;
      end
      if (mmio_writes != 1) $fatal(1, "device store issued %0d times", mmio_writes);
      if (c >= 40) $fatal(1, "device store did not complete");
      @(negedge clock);
      lsu_l1d.wvalid = 1'b0;
      dma_hold = 1'b0;
      probe_valid = 1'b0;
      probe_window = 1'b0;
      wait_idle(80);
      if (mmio_writes != 1) $fatal(1, "device store issued %0d times", mmio_writes);
      $display("PASS: RV%0d device store takes its response during a probe (wb=%0d)", XLEN,
               WriteBack);
    end
  endtask

  initial begin
    test_probe_keeps_device_store_response();
    if (!WriteBack) begin
      // The other cases need dirty lines.
      $display("PASS: tb_l1d_dma_coherence RV%0d WriteBack=0", XLEN);
      $finish;
    end
    if (!L2Inclusive) begin
      if (BeatWords > 1) test_line_beats();
      test_mmio_load_drains_store_mshr();
      test_probe_preserves_store_dirty_mshr();
      for (int k = 0; k < 4; k++) test_probed_refills(k[0], k[1]);
    end else begin
      test_inclusive_dma_hold_fairness();
    end
    test_probe_wb_does_not_alias_bus_store();
    test_stores_and_walks_between_dma();
    $display("PASS: tb_l1d_dma_coherence RV%0d L2Inclusive=%0d", XLEN, L2Inclusive);
    $finish;
  end
endmodule
