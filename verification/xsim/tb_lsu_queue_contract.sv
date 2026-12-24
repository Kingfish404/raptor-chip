`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// ---- tb_lsu_sq_random ----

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
    result |= exu_ioq_bcast.valid && exu_ioq_bcast.wen
        && (exu_ioq_bcast.tval[11:WordOffBits] == addr[11:WordOffBits]);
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
              || (exu_lsu.rvalid_b && exu_ioq_bcast.tval[11:WordOffBits]
                  == exu_lsu.raddr_b[11:WordOffBits]));
      if (allocation_conflict || (match >= 0 &&
          (store_epoch[match] != context_epoch || model_vaddr[match][31:WordOffBits]
              != probe_addr[31:WordOffBits]))) begin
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
        "PASS: SQ seed=%0d wrap=%0d flush=%0d conc=%0d alias=%0d mmu=%0d fwd=%0d part=%0d drn=%0d",
        seed, cover_wrap, cover_flush, cover_concurrent, cover_mmu_alias, cover_mmu_bypass,
        cover_exact_fwd, cover_partial_block, drain_count);
    $finish;
  end
endmodule

// ---- tb_lsu_killed_consumer ----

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
