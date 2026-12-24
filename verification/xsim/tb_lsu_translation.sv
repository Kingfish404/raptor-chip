`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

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

  // Doubleword stores put 8-n bytes in one page and n in the next. PMP entry 0
  // ends `last` bytes into the second page and no entry allows what follows.
  task automatic store_page_pmp;
    localparam int Grain = 1 << `RAPT_PMP_GRANULARITY_LOG2;
    pmp_update.cfg_r = 3;
    pmp_update.mode_off = ~`RAPT_PMP_NUM'(3);
    pmp_update.mode_tor = 1;
    pmp_update.mode_napot = 2;
    for (int last = 0; last <= 8; last += 4) begin
      pmp_update.addr_we = 1;
      pmp_update.cfg_we = 3;
      pmp_update.addr_idx = 0;
      pmp_update.raw_addr = $bits(pmp_update.raw_addr)'((PA + XLEN'(4096 + last)) >> 2);
      tick(1);
      pmp_update.addr_idx = 1;
      pmp_update.raw_addr = $bits(pmp_update.raw_addr)'((RootPage << 10) | 'h1ff);
      pmp_update.napot_mask = $bits(pmp_update.napot_mask)'('h3ff);
      tick(1);
      pmp_update.addr_we = 0;
      pmp_update.cfg_we = 0;
      // The second round finds both pages in the TLB.
      for (int round = 0; round < 2; round++)
      for (int n = 1; n < 8; n++) begin
        dispatch[0] = '0;
        dispatch[0].uop.execute.memory.store = 1;
        dispatch[0].uop.execute.int_op.alu = `RAPT_SD_WSTRB;
        dispatch[0].uop.execute.fp.valid = XLEN == 32;
        dispatch[0].uop.execute.fp.op = `RAPT_FP_OP_FSD;
        dispatch[0].op1 = VA + XLEN'(4096 - 8 + n);
        disp_ioq.accept[0] = 1;
        tick(1);
        disp_ioq.accept[0] = 0;
        for (int c = 0; c < 200 && !exu_ioq_bcast.valid; c++) tick(1);
        check(exu_ioq_bcast.valid && exu_ioq_bcast.trap == (n > last / Grain * Grain), $sformatf(
              "store with %0d bytes in the second page, PMP allows %0d: valid=%0d trap=%0d cause=%0d",
              n,
              last / Grain * Grain,
              exu_ioq_bcast.valid,
              exu_ioq_bcast.trap,
              exu_ioq_bcast.cause
              ));
        if (exu_ioq_bcast.trap)
          check(exu_ioq_bcast.cause == 7 && exu_ioq_bcast.tval == VA + 4096,
                "fault in the second page lost its cause or address");
        cmu_bcast.flush_pipe = 1;
        tick(1);
        cmu_bcast.flush_pipe = 0;
        tick(2);
        cases++;
      end
    end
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
    if ($test$plusargs("STORE_PAGE_PMP")) begin
      store_page_pmp();
      $display("PASS: page-crossing store PMP bytes XLEN=%0d cases=%0d", XLEN, cases);
      $finish;
    end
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
