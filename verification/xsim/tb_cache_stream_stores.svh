// Store, probe and page-walk scenarios for tb_cache_stream.
  task automatic idle;
    for (int n = 0; n < 10000; n++) begin
      @(negedge clock);
      if (lsu_l1d.idle && !rd_busy && !axi.rvalid && !wr_busy && !b_wait && !axi.bvalid) return;
    end
    $fatal(1, "cache stream did not drain");
  endtask
  task automatic resident_store_hit;
    #1;
    if (!lsu_l1d.wready || !dut.local_store_ready || lsu_l1d.werr || l1d_bus.wvalid)
      $fatal(1, "resident write-back hit did not acknowledge locally");
  endtask
  task automatic store_miss_prefetch;
    localparam logic [XLEN-1:0] Base = XLEN'('h80074400);
    localparam logic [XLEN-1:0] Target = Base + XLEN'(LineBytes);
    bit seen;
    seen = 0;
    @(negedge clock);
    lsu_l1d.wvalid = 1;
    lsu_l1d.waddr = Base | XLEN'(4095 - LineBytes + 1);
    lsu_l1d.wdata = 8;
    lsu_l1d.walu = 1;
    #1;
    if (!dut.bus_store_offer || dut.store_pf_train)
      $fatal(1, "cold last-line store tried to prefetch across the page");
    lsu_l1d.waddr = Base;
    for (int i = 0; i < 10000; i++) begin
      #1;
      if (lsu_l1d.wready) break;
      @(negedge clock);
    end
    check_store_response : assert (lsu_l1d.wready && !lsu_l1d.werr);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    for (int i = 0; i < 10000 && !seen; i++) begin
      #1;
      if (l1d_bus.arvalid && l1d_bus.rready && l1d_bus.ar_mshr && l1d_bus.araddr == Target) begin
        if (l1d_bus.noallocate) $fatal(1, "prefetch lost inclusive directory ownership");
        seen = 1;
      end
      @(negedge clock);
    end
    if (!seen) $fatal(1, "cold store did not prefetch the following RAM line");
    idle();
    load(Target, ram[index_of(Target)], 1);
    $display("PASS: cold store prefetch installs an inclusive RAM line RV%0d", XLEN);
  endtask

  task automatic adjacent_store_hits;
    localparam logic [XLEN-1:0] Base = XLEN'('h80075100);
    logic [XLEN-1:0] expected[2];
    for (int i = 0; i < 2; i++) begin
      expected[i] = ram[index_of(Base+XLEN'(i*LineBytes))];
      load(Base + XLEN'(i * LineBytes), expected[i]);
    end
    @(negedge clock);
    for (int i = 0; i < 8; i++) begin
      automatic int word_index = i / 2 % 2;
      automatic int lane = i % WordBytes;
      lsu_l1d.wvalid = 1;
      lsu_l1d.waddr = Base + XLEN'(word_index * LineBytes + lane);
      lsu_l1d.walu = 1;
      lsu_l1d.wdata = XLEN'(128 + i);
      expected[word_index][8*lane+:8] = 8'(128 + i);
      resident_store_hit();
      @(negedge clock);
    end
    lsu_l1d.wvalid = 0;
    for (int i = 0; i < 2; i++) load(Base + XLEN'(i * LineBytes), expected[i], 1);
    $display("PASS: eight consecutive resident byte stores RV%0d", XLEN);
  endtask

  task automatic load_during_store_update;
    localparam logic [XLEN-1:0] Base = XLEN'('h80075100);
    logic [XLEN-1:0] expected;
    load(Base, ram[index_of(Base)]);
    load(Base + 8, ram[index_of(Base+8)], 1);
    lsu_l1d.ordered = 0;
    for (int collision = 0; collision < 2; collision++) begin
      @(negedge clock);
      lsu_l1d.waddr = Base;
      lsu_l1d.walu = 1;
      lsu_l1d.wdata = XLEN'(128 + collision);
      lsu_l1d.wvalid = 1;
      resident_store_hit();
      @(negedge clock);
      lsu_l1d.wvalid = 0;
      lsu_l1d.raddr = collision == 0 ? Base + 8 : Base;
      lsu_l1d.rvalid = 1;
      expected = ram[index_of(lsu_l1d.raddr)];
      if (collision != 0) expected[7:0] = 8'd129;
      @(negedge clock);
      if (collision != 0) begin
        if (lsu_l1d.rready) $fatal(1, "load consumed a bank reserved by the store");
        @(negedge clock);
      end
      if (!lsu_l1d.rready || lsu_l1d.trap || lsu_l1d.rdata != expected)
        $fatal(1, "incorrect load timing or data during resident write, collision=%0d", collision);
      @(negedge clock);
      lsu_l1d.rvalid = 0;
      idle();
    end
    lsu_l1d.ordered = 1;
    $display("PASS: resident store overlap and bank replay RV%0d", XLEN);
  endtask

  task automatic store_response_hit_transition;
    logic [XLEN-1:0] base;
    base = XLEN'('h80078000);
    @(negedge clock);
    lsu_l1d.waddr = base;
    lsu_l1d.wdata = XLEN'('h11112222);
    lsu_l1d.walu = 8'({WordBytes{1'b1}});
    lsu_l1d.wvalid = 1;
    for (int n = 0; n < 10000 && !lsu_l1d.wready; n++) @(negedge clock);
    if (!lsu_l1d.wready) $fatal(1, "first cold store timed out");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wdata = XLEN'('h33334444);
    for (int n = 0; n < 10000; n++) begin
      #1;
      if (lsu_l1d.wready) break;
      @(negedge clock);
    end
    if (!lsu_l1d.wready) $fatal(1, "second same-word store timed out");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.waddr = base + XLEN'(LineBytes);
    lsu_l1d.wdata = XLEN'('h55556666);
    for (int n = 0; n < 10000; n++) begin
      #1;
      if (lsu_l1d.wready) break;
      @(negedge clock);
    end
    if (!lsu_l1d.wready) $fatal(1, "third different-line store timed out");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    idle();
    load(base + XLEN'(LineBytes + WordBytes), ram[index_of(base+XLEN'(LineBytes+WordBytes))]);
    load(base + XLEN'(LineBytes), XLEN'('h55556666));
    load(base, XLEN'('h33334444));
    $display("PASS: store response retains ownership across miss-to-hit transition RV%0d", XLEN);
  endtask
  task automatic clean_probe_with_pending_victim;
    logic [XLEN-1:0] base;
    base = XLEN'('h8007c100);
    @(negedge clock);
    lsu_l1d.waddr = base;
    lsu_l1d.wdata = XLEN'('h11227788);
    lsu_l1d.walu = 8'({WordBytes{1'b1}});
    lsu_l1d.wvalid = 1;
    for (int n = 0; n < 10000 && !lsu_l1d.wready; n++) @(negedge clock);
    if (!lsu_l1d.wready) $fatal(1, "partial clean-line setup timed out");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    idle();
    fork
      instruction_read(base + XLEN'(2 * WordBytes));
      begin
        bit instruction_accepted;
        instruction_accepted = 0;
        for (int cycle = 0; cycle < 10000 && !instruction_accepted; cycle++) begin
          @(posedge clock);
          instruction_accepted = cpu_axi.arvalid && cpu_axi.arready && cpu_axi.arid == 1;
        end
        if (!instruction_accepted) $fatal(1, "owner-Get test did not issue its I-side request");
        // This miss proposes releasing the clean partial L1D line on the
        // edge that the earlier I-side Get enters its owner Probe state.
        load(base + XLEN'(WordBytes), ram[index_of(base+XLEN'(WordBytes))]);
      end
    join
    load(base, XLEN'('h11227788));
    $display("PASS: clean owner Probe bypasses an unstarted voluntary victim Release RV%0d", XLEN);
  endtask
  task automatic store_word_for_probe_test(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                                           input bit require_local = 0);
    bit accepted_local;
    accepted_local = 0;
    @(negedge clock);
    lsu_l1d.waddr = addr;
    lsu_l1d.wdata = data;
    lsu_l1d.walu = 8'({WordBytes{1'b1}});
    lsu_l1d.wvalid = 1;
    for (int cycle = 0; cycle < 10000; cycle++) begin
      #1;
      if (lsu_l1d.wready) break;
      @(posedge clock);
      if (dut.store_accept && dut.local_store_ready) accepted_local = 1;
      @(negedge clock);
    end
    if (!lsu_l1d.wready) $fatal(1, "probe test store timed out addr=%h", addr);
    if (require_local && !(accepted_local || dut.local_store_ready))
      $fatal(1, "other-victim setup store did not dirty locally addr=%h", addr);
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    idle();
    repeat (3) @(negedge clock);
  endtask
  task automatic clean_probe_with_other_dirty_victim;
    localparam int SetStride = (1 << `RAPT_L1D_LEN) * LineBytes;
    logic [XLEN-1:0] probe_line, victim_base, miss_line;
    probe_line = XLEN'('h8007d100);
    victim_base = XLEN'('h8007d200);
    miss_line = victim_base + XLEN'(`RAPT_L1D_N_WAYS * SetStride);
    store_word_for_probe_test(probe_line, XLEN'('h11223344));
    load(probe_line, XLEN'('h11223344));
    // Cold stores may bypass the inclusive L1D. Acquire and dirty every way in
    // another set so the concurrent demand must replace a genuinely dirty line.
    for (int way = 0; way < `RAPT_L1D_N_WAYS; way++) begin
      automatic logic [XLEN-1:0] addr = victim_base + XLEN'(way * SetStride);
      load(addr, ram[index_of(addr)]);
      store_word_for_probe_test(addr, XLEN'('h55667788 + way), 1);
    end
    hold_probe_ack = 1;
    fork
      begin
        bit probe_seen;
        probe_seen = 0;
        for (int cycle = 0; cycle < 10000 && !probe_seen; cycle++) begin
          @(posedge clock);
          probe_seen = l2_probe_valid;
        end
        if (!probe_seen) $fatal(1, "other-victim test did not issue its Probe");
        begin
          bit saw_victim;
          saw_victim = 0;
          repeat (12) begin
            @(posedge clock);
            if (l2_probe_valid && dut.wb_victim_request && dut.load_victim_dirty) saw_victim = 1;
          end
          if (!saw_victim) $fatal(1, "held clean Probe failed to overlap a dirty L1D victim");
        end
        @(negedge clock);
        hold_probe_ack = 0;
      end
      instruction_read(probe_line + XLEN'(2 * WordBytes));
      begin
        bit instruction_accepted;
        instruction_accepted = 0;
        for (int cycle = 0; cycle < 10000 && !instruction_accepted; cycle++) begin
          @(posedge clock);
          instruction_accepted = cpu_axi.arvalid && cpu_axi.arready && cpu_axi.arid == 1;
        end
        if (!instruction_accepted) $fatal(1, "other-victim test did not issue its I-side request");
        load(miss_line, ram[index_of(miss_line)]);
      end
    join
    for (int way = 0; way < `RAPT_L1D_N_WAYS; way++)
      load(victim_base + XLEN'(way * SetStride), XLEN'('h55667788 + way));
    load(probe_line, XLEN'('h11223344));
    $display("PASS: clean Probe preserves a different dirty victim's Release ordering RV%0d", XLEN);
  endtask
  task automatic writeback_response_ownership_race;
    logic [XLEN-1:0] expected;
    int requests_before, responses_before, beats_before;
    requests_before = write_requests;
    responses_before = responses;
    beats_before = write_beats;
    expected = XLEN == 64 ? XLEN'('hcafebabe13572468) : XLEN'('h1357a568);
    hold_write_response = 1;

    // Dirty a resident word with a partial-store RMW, then issue a
    // write-through partial miss and hold its B response.  A drain requested
    // in that window must not mistake the older store response for a WB beat.
    @(negedge clock);
    lsu_l1d.waddr = XLEN'('h80000000) + (XLEN == 64 ? XLEN'(4) : XLEN'(1));
    lsu_l1d.wdata = XLEN == 64 ? XLEN'('hcafebabe) : XLEN'('ha5);
    lsu_l1d.walu = XLEN == 64 ? 8'h0f : 8'h01;
    lsu_l1d.wvalid = 1;
    resident_store_hit();
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.waddr = XLEN'('h80000000) + XLEN'(ColdStoreOffset);
    lsu_l1d.wdata = XLEN'('h5a);
    lsu_l1d.walu = 8'h01;

    for (int cycle = 0; cycle < 10000 && write_beats == beats_before; cycle++) @(negedge clock);
    if (write_beats == beats_before || !b_wait || lsu_l1d.wready)
      $fatal(1, "write-through setup did not reach a held B response");
    writeback_drain = 1;
    repeat (16) begin
      @(negedge clock);
      if (!dut.dirty_any || dut.wb_valid || lsu_l1d.wready)
        $fatal(1, "WB stole or bypassed an older L1D store response");
    end

    hold_write_response = 0;
    for (int cycle = 0; cycle < 10000 && !lsu_l1d.wready; cycle++) @(negedge clock);
    if (!lsu_l1d.wready || lsu_l1d.werr || dut.wb_valid)
      $fatal(1, "older L1D store response was not returned to its owner");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    for (int cycle = 0; cycle < 10000 && !writeback_idle; cycle++) @(negedge clock);
    if (!writeback_idle || writeback_error || ram[0] != expected
        || write_requests - requests_before != 2 || responses - responses_before != 2)
      $fatal(
          1,
          "WB response ownership race failed data=%h expected=%h aw=%0d b=%0d",
          ram[0],
          expected,
          write_requests - requests_before,
          responses - responses_before
      );
    writeback_drain = 0;
    load(XLEN'('h80000000), expected, 1);
    lsu_l1d.waddr = XLEN'('h80000000);
    lsu_l1d.walu = 8'({WordBytes{1'b1}});
    $display("PASS: WB preserves older store response ownership RV%0d", XLEN);
  endtask
  int local_pte_reads, external_pte_reads, pte_cycles, max_pte_cycles;
  always @(posedge clock) begin
    if (dut.ptw_inspect) pte_cycles++;
    if (dut.dptw_return) begin
      local_pte_reads++;
      if (pte_cycles + 1 > max_pte_cycles) max_pte_cycles = pte_cycles + 1;
      pte_cycles = 0;
    end
    if (l1d_bus.arvalid && l1d_bus.ar_ptw && l1d_bus.rready) external_pte_reads++;
  end

  task automatic dirty_pte(input logic [XLEN-1:0] addr, value);
    load(addr, ram[index_of(addr)]);
    store_word_for_probe_test(addr, value, 1);
    if (ram[index_of(addr)] == value) $fatal(1, "PTE setup reached backing RAM");
  endtask

  task automatic sfence_pages;
    @(negedge clock);
    cmu_bcast.sfence_all_vpn = 1;
    cmu_bcast.sfence_all_asid = 1;
    cmu_bcast.sfence_valid = 1;
    @(negedge clock);
    cmu_bcast.sfence_valid = 0;
  endtask

  task automatic expect_load_fault(input logic [XLEN-1:0] va, expected_cause);
    @(negedge clock);
    lsu_l1d.raddr = va;
    lsu_l1d.ralu = XLEN == 64 ? 5'b00011 : 5'b00010;
    lsu_l1d.rvalid = 1;
    for (int n = 0; n < 200 && !lsu_l1d.rready; n++) @(negedge clock);
    if (!lsu_l1d.rready || !lsu_l1d.trap || lsu_l1d.cause != expected_cause)
      $fatal(
          1, "translated load %h expected cause %0d, got %0d", va, expected_cause, lsu_l1d.cause
      );
    @(negedge clock);
    lsu_l1d.rvalid = 0;
    idle();
  endtask

  task automatic ptw_resident_levels;
    localparam logic [XLEN-1:0] Va = XLEN'('h41083000), Pa = XLEN'('h80005000);
    localparam logic [XLEN-1:0] Root = XLEN'('h8000a000), Mid = XLEN'('h8000b000);
    localparam logic [XLEN-1:0] Leaf = XLEN'('h8000c000);
    localparam logic [XLEN-1:0] LeafWord = Leaf
        + XLEN'(WordBytes * (int'(Va >> 12) & (XLEN == 64 ? 511 : 1023)));
    localparam int Levels = XLEN == 64 ? 3 : 2;
    int accepted;
    if (XLEN == 64) begin
      dirty_pte(Root + XLEN'(WordBytes * (int'(Va >> 30) & 511)), (Mid >> 2) | XLEN'(1));
      dirty_pte(Mid + XLEN'(WordBytes * (int'(Va >> 21) & 511)), (Leaf >> 2) | XLEN'(1));
    end else begin
      dirty_pte(Root + XLEN'(WordBytes * (int'(Va >> 22) & 1023)), (Leaf >> 2) | XLEN'(1));
    end
    dirty_pte(LeafWord, (Pa >> 2) | XLEN'(7));
    @(negedge clock);
    pmp_update.addr_we = 1;
    pmp_update.addr_idx = 0;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = '1;
    pmp_update.mode_off = ~`RAPT_PMP_NUM'(1);
    pmp_update.mode_napot = 1;
    pmp_update.cfg_r = 1;
    @(negedge clock);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    csr_bcast.priv = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = `RAPT_CSR_SATP_PPN_W'(Root >> 12);
    expect_load_fault(Va, XLEN'(`RAPT_CAUSE_LOAD_PAGE_FAULT));
    if (local_pte_reads != Levels || external_pte_reads != 0 || max_pte_cycles > 4)
      $fatal(
          1,
          "A=0 walk: hits=%0d external=%0d latency=%0d",
          local_pte_reads,
          external_pte_reads,
          max_pte_cycles
      );
    // Software sets A/D in L1D and fences before retrying the original VA.
    store_word_for_probe_test(LeafWord, (Pa >> 2) | XLEN'('hc7), 1);
    sfence_pages();
    load(Va, ram[index_of(Pa)]);
    if (local_pte_reads != 2 * Levels || external_pte_reads != 0 || max_pte_cycles > 4)
      $fatal(
          1,
          "A/D retry: hits=%0d external=%0d latency=%0d",
          local_pte_reads,
          external_pte_reads,
          max_pte_cycles
      );
    accepted = local_pte_reads;
    @(negedge clock);
    pmp_update.cfg_we = '1;
    pmp_update.cfg_r = 0;
    @(negedge clock);
    pmp_update.cfg_we = 0;
    sfence_pages();
    expect_load_fault(Va, XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT));
    if (local_pte_reads != accepted || external_pte_reads != 0)
      $fatal(1, "PMP denied resident root PTE returned data");
    $display("PASS: %0d dirty PTE levels, A/D repair, PMP denial, maximum %0d clocks RV%0d",
             Levels, max_pte_cycles, XLEN);
  endtask

  task automatic cached_i_pte(input logic [XLEN-1:0] address, expected, input bit dirty);
    int cycles, reads;
    reads = read_requests;
    cycles = 0;
    l1i_bus.araddr = address;
    l1i_bus.ar_ptw = 1;
    l1i_bus.arvalid = 1;
    do begin
      @(posedge clock);
      cycles++;
      if (cycles > 4) $fatal(1, "resident PTE exceeded four clocks");
    end while (!l1i_bus.rready);
    @(negedge clock);
    l1i_bus.arvalid = 0;
    while (!l1i_bus.ptw_rvalid && cycles < 5) begin
      @(negedge clock);
      cycles++;
    end
    if (!l1i_bus.ptw_rvalid || l1i_bus.ptw_rerr || l1i_bus.rdata != expected
        || cycles > 4 || read_requests != reads || (dirty && ram[index_of(
            address
        )] == expected))
      $fatal(1, "resident PTE failed local lookup, cycles=%0d", cycles);
    $display("Resident I-PTW dirty=%0d response in %0d clocks RV%0d", dirty, cycles, XLEN);
    @(posedge clock);
    @(negedge clock);
    l1i_bus.ar_ptw = 0;
    idle();
  endtask

  task automatic ptw_dirty_publication;
    logic [XLEN-1:0] address, expected;
    address = XLEN'('h80009000);
    expected = XLEN'('h12345678);
    load(address, ram[index_of(address)]);
    cached_i_pte(address, ram[index_of(address)], 0);
    @(negedge clock);
    lsu_l1d.waddr = address;
    lsu_l1d.wdata = expected;
    lsu_l1d.walu = 8'({WordBytes{1'b1}});
    lsu_l1d.wvalid = 1;
    resident_store_hit();
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    repeat (4) @(negedge clock);
    if (writeback_idle || ram[index_of(address)] == expected)
      $fatal(1, "PTE store did not retain dirty ownership");
    cached_i_pte(address, expected, 1);
    $display("PASS: WB PTW reads published dirty PTE RV%0d", XLEN);
  endtask

  // A PTW read must exclude every new SQ write, including a partial miss
  // that cannot complete in the write-back cache and uses the bus instead.
  task automatic ptw_read_partial_store;
    logic [XLEN-1:0] address, expected;
    address = XLEN'('h8000d000);
    expected = ram[index_of(address)];
    hold_read_response = 1;
    @(negedge clock);
    l1i_bus.araddr = address;
    l1i_bus.ar_ptw = 1;
    l1i_bus.arvalid = 1;
    #1;
    for (int cycle = 0; cycle < 10000 && !l1i_bus.rready; cycle++) @(negedge clock);
    if (!l1i_bus.rready) $fatal(1, "PTW read was not captured");
    @(posedge clock);
    @(negedge clock);
    l1i_bus.arvalid = 0;
    lsu_l1d.waddr = address;
    lsu_l1d.wdata = XLEN'('h5a);
    lsu_l1d.walu = 8'h01;
    lsu_l1d.wvalid = 1;
    repeat (24) begin
      #1;
      if (lsu_l1d.wready || l1d_bus.wvalid)
        $fatal(1, "partial store miss overtook an outstanding I-side PTW read");
      @(negedge clock);
    end
    hold_read_response = 0;
    for (int cycle = 0; cycle < 10000 && !l1i_bus.ptw_rvalid; cycle++) @(negedge clock);
    if (!l1i_bus.ptw_rvalid || l1i_bus.ptw_rerr || l1i_bus.rdata != expected)
      $fatal(1, "PTW read saw a younger partial store");
    @(posedge clock);
    @(negedge clock);
    l1i_bus.ar_ptw = 0;
    for (int cycle = 0; cycle < 10000 && !lsu_l1d.wready; cycle++) @(negedge clock);
    if (!lsu_l1d.wready || lsu_l1d.werr) $fatal(1, "partial store did not resume after PTW");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    expected[7:0] = 8'h5a;
    load(address, expected);
    $display("PASS: WB PTW read orders partial store misses RV%0d", XLEN);
  endtask

  task automatic ptw_read_older_store(input bit data_side);
    logic [XLEN-1:0] address;
    int ptw_before;
    ptw_before = i_ptw_requests;
    address = data_side ? XLEN'('h8000b000) : XLEN'('h8000c000);
    hold_write_response = 1;
    @(negedge clock);
    lsu_l1d.waddr = address;
    // Clear V in the root PTE: the data walk must observe a page fault.
    lsu_l1d.wdata = 0;
    lsu_l1d.walu = 8'h01;
    lsu_l1d.wvalid = 1;
    for (int cycle = 0; cycle < 10000 && !b_wait; cycle++) @(negedge clock);
    if (!b_wait) $fatal(1, "PTW ordering setup did not hold the older store");
    if (data_side) begin
      csr_bcast.satp_ppn = `RAPT_CSR_SATP_PPN_W'(address >> 12);
      csr_bcast.dmmu_en = 1;
      exu_l1d.mmu_en = 1;
      exu_l1d.vaddr = 0;
      exu_l1d.walu = 8'h01;
      exu_l1d.valid = 1;
    end else begin
      l1i_bus.araddr = address;
      l1i_bus.ar_ptw = 1;
      l1i_bus.arvalid = 1;
    end
    repeat (24) begin
      #1;
      if ((data_side && dut.ptw_req) || l1i_bus.rready || l1d_bus.arvalid)
        $fatal(1, "PTW read overtook an older pending store, data_side=%0d", data_side);
      @(negedge clock);
    end
    hold_write_response = 0;
    for (int cycle = 0; cycle < 10000 && !lsu_l1d.wready; cycle++) @(negedge clock);
    if (!lsu_l1d.wready) $fatal(1, "older store did not complete before PTW read");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    if (data_side) begin
      hold_read_response = 1;
      for (int cycle = 0; cycle < 10000 && !dut.ptw_busy; cycle++) @(negedge clock);
      if (!dut.ptw_busy) $fatal(1, "data PTW did not start after older store");
      lsu_l1d.wdata = XLEN'('h80);
      lsu_l1d.wvalid = 1;
      repeat (24) begin
        #1;
        if (lsu_l1d.wready || l1d_bus.wvalid)
          $fatal(1, "partial store miss overtook an outstanding D-side PTW read");
        @(negedge clock);
      end
      hold_read_response = 0;
      for (int cycle = 0; cycle < 10000 && !exu_l1d.trap; cycle++) @(negedge clock);
      if (!exu_l1d.trap || exu_l1d.cause != `RAPT_CAUSE_STORE_PAGE_FAULT)
        $fatal(1, "data PTW did not consume the updated invalid PTE");
      exu_l1d.valid = 0;
      exu_l1d.mmu_en = 0;
      csr_bcast.dmmu_en = 0;
      for (int cycle = 0; cycle < 10000 && !lsu_l1d.wready; cycle++) @(negedge clock);
      if (!lsu_l1d.wready) $fatal(1, "younger store did not resume after data PTW");
      @(posedge clock);
      @(negedge clock);
      lsu_l1d.wvalid = 0;
    end else begin
      // The bus may capture PTW while the registered SQ acknowledgement is visible.
      for (int cycle = 0; cycle < 10000 && i_ptw_requests == ptw_before; cycle++) @(negedge clock);
      if (i_ptw_requests != ptw_before + 1)
        $fatal(1, "I-side PTW did not resume exactly once after store");
      l1i_bus.arvalid = 0;
      for (int cycle = 0; cycle < 10000 && !l1i_bus.ptw_rvalid; cycle++) @(negedge clock);
      if (!l1i_bus.ptw_rvalid || l1i_bus.ptw_rerr || l1i_bus.rdata != ram[index_of(address)])
        $fatal(1, "I-side PTW did not consume the older store");
      @(posedge clock);
      @(negedge clock);
      l1i_bus.ar_ptw = 0;
    end
    idle();
    $display("PASS: WB PTW waits for older bus store RV%0d data_side=%0d", XLEN, data_side);
  endtask

  // A PTW read requests a D-cache drain. That request must not swallow
  // the one-cycle response of a store already accepted by the bus.
  task automatic ptw_read_pending_store;
    logic [XLEN-1:0] address, expected;
    int requests_before, ptw_before;
    ptw_before = i_ptw_requests;
    address = XLEN'('h8000e000);
    expected = (ram[index_of(address)] & ~XLEN'('hff)) | XLEN'('h5a);
    requests_before = write_requests;
    hold_write_response = 1;
    @(negedge clock);
    lsu_l1d.waddr = address;
    lsu_l1d.wdata = XLEN'('h5a);
    lsu_l1d.walu = 8'h01;
    lsu_l1d.wvalid = 1;
    for (int cycle = 0; cycle < 10000 && !b_wait; cycle++) @(negedge clock);
    if (!b_wait || lsu_l1d.wready) $fatal(1, "older store did not reach held B response");
    l1i_bus.araddr = address;
    l1i_bus.ar_ptw = 1;
    l1i_bus.arvalid = 1;
    repeat (8) @(negedge clock);
    hold_write_response = 0;
    for (int cycle = 0; cycle < 10000 && !l1d_bus.wready; cycle++) @(negedge clock);
    if (!l1d_bus.wready || lsu_l1d.wready || l1i_bus.ptw_rvalid)
      $fatal(1, "PTW overlap bypassed the SQ acknowledgement register");
    @(negedge clock);
    if (!lsu_l1d.wready || lsu_l1d.werr || l1i_bus.ptw_rvalid)
      $fatal(1, "PTW drain swallowed the older SQ store response");
    @(posedge clock);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
    for (int cycle = 0; cycle < 10000 && i_ptw_requests == ptw_before; cycle++) @(negedge clock);
    if (i_ptw_requests != ptw_before + 1)
      $fatal(1, "PTW read was not accepted exactly once after older store");
    l1i_bus.arvalid = 0;
    for (int cycle = 0; cycle < 10000 && !l1i_bus.ptw_rvalid; cycle++) @(negedge clock);
    if (!l1i_bus.ptw_rvalid || l1i_bus.ptw_rerr || l1i_bus.rdata != expected)
      $fatal(1, "PTW read did not observe the older store");
    @(posedge clock);
    @(negedge clock);
    l1i_bus.ar_ptw = 0;
    idle();
    load(address, expected);
    if (write_requests != requests_before + 1)
      $fatal(1, "PTW overlap duplicated a store transaction");
    $display("PASS: WB PTW drain preserves older SQ response RV%0d", XLEN);
  endtask
