`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_l1i_access_sizes ----
// Compare the late-select fetch checker with the original dynamic-size PMP
// interface. This is a combinational equivalence regression, not a timing test.
// Lookahead words follow the primary fetch word (aligned PC + 4/8) and their
// PMP result may be conservative: a lookahead may be suppressed, never passed
// when the precise check would fault.
module tb_l1i_access_sizes;
  localparam int XLEN = `RAPT_XLEN;
  localparam int AW = `RAPT_PADDR_BITS - 2;
  localparam int G = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam logic [AW-1:0] LowMask = (AW'(1) << G) - 1;
  localparam int N = `RAPT_PMP_NUM;
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  logic [XLEN-1:0] addr[4];
  logic sram_data_ready, is_c, tlb_hit;
  logic [6:0] itlb_pte, ptw_result_pte;
  wire [3:0] ref_fault, ref_fault_lo;
  wire [1:0] fetch_fault, fetch_fault_lo, ptw_fault, n1_fault, n2_fault;
  wire [1:0] tlb_fault, walk_fault;
  int unsigned rng = 32'h9e3779b9;
  int unsigned cases_checked = 0, lookahead_checked = 0, lookahead_conservative = 0;

  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  function automatic logic [XLEN-1:0] random_addr();
    logic [31:0] hi, lo;
    hi = random_word();
    lo = random_word();
    return XLEN'({hi, lo});
  endfunction
  function automatic logic pte_fault(input logic [6:0] pte);
    return !pte[2] || !pte[5]
        || (csr_bcast.priv == `RAPT_PRIV_U && !pte[3])
        || (csr_bcast.priv == `RAPT_PRIV_S && pte[3]);
  endfunction

  for (genvar look = 0; look < 2; look++) begin : g_dut
    rapt_l1i_access #(
        .XLEN(XLEN),
        .Lookahead(look != 0)
    ) dut (
        .csr_bcast,
        .pmp_state,
        .pc_ifu(addr[0]),
        .ptw_araddr(addr[1]),
        .lookahead_n1_addr(addr[2]),
        .lookahead_n2_addr(addr[3]),
        .lookahead_n3_addr('0),
        .lookahead_n4_addr('0),
        .sram_data_ready,
        .is_c,
        .tlb_hit,
        .itlb_pte,
        .ptw_result_pte,
        .pf_fetch_tlb(tlb_fault[look]),
        .pf_fetch_ptw(walk_fault[look]),
        .pmp_fetch_pmp_fault(fetch_fault[look]),
        .pmp_fetch_fault_lo(fetch_fault_lo[look]),
        .pmp_iptw_fault(ptw_fault[look]),
        .pmp_n1_fetch_fault(n1_fault[look]),
        .pmp_n2_fetch_fault(n2_fault[look]),
        .pmp_n3_fetch_fault(),
        .pmp_n4_fetch_fault()
    ,
        .shared_check_active(1'b0),
        .shared_check_addr('0),
        .shared_check_size_m1('0),
        .shared_check_priv('0),
        .shared_check_read(1'b0)
    );
  end
  for (genvar p = 0; p < 4; p++) begin : g_reference
    rapt_pmp #(
        .XLEN(XLEN)
    ) reference_pmp (
        .addr(addr[p]),
        .size_m1(p == 1 ? 4'(XLEN / 8 - 1)
            : (p == 0 && sram_data_ready && is_c ? 4'd1 : 4'd3)),
        .priv(p == 1 ? `RAPT_PRIV_S : csr_bcast.priv),
        .op_r(p == 1),
        .op_w(1'b0),
        .op_x(p != 1),
        .pmp_raw_addr(pmp_state.pmp_raw_addr),
        .pmp_napot_mask(pmp_state.pmp_napot_mask),
        .pmp_cfg_r(pmp_state.pmp_cfg_r),
        .pmp_cfg_w(pmp_state.pmp_cfg_w),
        .pmp_cfg_x(pmp_state.pmp_cfg_x),
        .pmp_cfg_l(pmp_state.pmp_cfg_l),
        .pmp_mode_off(pmp_state.pmp_mode_off),
        .pmp_mode_tor(pmp_state.pmp_mode_tor),
        .pmp_mode_na4(pmp_state.pmp_mode_na4),
        .pmp_mode_napot(pmp_state.pmp_mode_napot),
        .fault(ref_fault[p]),
        .fault_lo_o(ref_fault_lo[p])
    );
  end

  task automatic check_outputs;
    for (int look = 0; look < 2; look++) begin
      assert (fetch_fault[look] === ref_fault[0] && fetch_fault_lo[look] === ref_fault_lo[0])
      else
        $fatal(
            1,
            "fetch mismatch case=%0d XLEN=%0d ready=%b c=%b addr=%h",
            cases_checked,
            XLEN,
            sram_data_ready,
            is_c,
            addr[0]
        );
      assert (ptw_fault[look] === (ref_fault[1] || !rapt_pkg::addr_ptw_readable(
          addr[1], 4'(XLEN / 8 - 1)
      )))
      else $fatal(1, "PTW mismatch");
      for (int k = 0; k < 2; k++) begin
        automatic logic precise = ref_fault[2+k] || !rapt_pkg::addr_executable(addr[2+k], 4'd3);
        automatic logic observed = k == 0 ? n1_fault[look] : n2_fault[look];
        if (look == 0)
          assert (observed === 1'b0)
          else $fatal(1, "disabled lookahead n%0d", k + 1);
        else begin
          assert (observed || !precise)
          else $fatal(1, "lookahead n%0d passed a faulting word addr=%h", k + 1, addr[2+k]);
          lookahead_checked++;
          if (observed && !precise) lookahead_conservative++;
        end
      end
      assert (tlb_fault[look] === (tlb_hit && pte_fault(
          itlb_pte
      )) && walk_fault[look] === pte_fault(
          ptw_result_pte
      ))
      else $fatal(1, "PTE permission mismatch");
    end
    cases_checked++;
  endtask

  initial begin
    for (int sample = 0; sample < 5000; sample ++) begin
      for (int i = 0; i < N; i++) begin
        int unsigned mode;
        pmp_state.pmp_raw_addr[i] = AW'(random_addr());
        pmp_state.pmp_napot_mask[i] = (pmp_state.pmp_raw_addr[i] | (LowMask >> 1))
            ^ ((pmp_state.pmp_raw_addr[i] | (LowMask >> 1)) + AW'(1));
        mode = random_word() % 4;
        pmp_state.pmp_mode_off[i] = mode == 0 || (mode == 2 && G != 0);
        pmp_state.pmp_mode_tor[i] = mode == 1;
        pmp_state.pmp_mode_na4[i] = mode == 2 && G == 0;
        pmp_state.pmp_mode_napot[i] = mode == 3;
      end
      pmp_state.pmp_cfg_r = N'(random_word());
      pmp_state.pmp_cfg_w = N'(random_word());
      pmp_state.pmp_cfg_x = N'(random_word());
      pmp_state.pmp_cfg_l = N'(random_word());
      csr_bcast.priv = 2'(random_word());
      tlb_hit = 1'(random_word());
      itlb_pte = 7'(random_word());
      ptw_result_pte = 7'(random_word());
      for (int p = 0; p < 4; p++) begin
        case (sample % 5)
          0: addr[p] = random_addr();
          1: addr[p] = (XLEN'(pmp_state.pmp_raw_addr[(sample + p) % N]) << 2)
              - XLEN'(2);
          2: addr[p] = (XLEN'(pmp_state.pmp_raw_addr[(sample + p) % N]) << 2);
          3: addr[p] = XLEN'((64'b1 << `RAPT_PADDR_BITS) - 2);
          default: addr[p] = XLEN'('h80000000 + 2 * p);
        endcase
      end
      addr[1] &= ~XLEN'(XLEN / 8 - 1);
      // rapt_l1i derives the lookahead words from the primary fetch PC.
      addr[2] = {addr[0][XLEN-1:2], 2'b00} + XLEN'(4);
      addr[3] = {addr[0][XLEN-1:2], 2'b00} + XLEN'(8);
      // Exercise every ready/is_c combination for each fixed address/state.
      // In particular, is_c must not narrow a check before SRAM is ready.
      for (int select_bits = 0; select_bits < 4; select_bits++) begin
        {sram_data_ready, is_c} = 2'(select_bits);
        #1;
        check_outputs();
      end
    end
    // Random PMP states place region edges everywhere; most lookahead words
    // must still be decided exactly rather than suppressed.
    if (lookahead_conservative * 2 > lookahead_checked)
      $fatal(
          1, "lookahead too conservative: %0d of %0d", lookahead_conservative, lookahead_checked
      );
    $display(
        "PASS: L1I fixed-size select equivalence XLEN=%0d cases=%0d lookahead=%0d conservative=%0d seed=9e3779b9",
        XLEN, cases_checked, lookahead_checked, lookahead_conservative);
    $finish;
  end
endmodule

// ---- tb_l1i_data_integrity ----
// Exercise the actual default I-cache data array and behavioral 1RW SRAM.
module tb_l1i_data_integrity #(
    parameter int SetBits = `RAPT_L1I_LEN,
    parameter int WordBits = `RAPT_L1I_LINE_LEN,
    parameter int Ways = `RAPT_L1I_N_WAYS
);
  localparam int Words   = 2 ** WordBits, Sets = 2 ** SetBits;
  localparam int WayBits = Ways > 1 ? $clog2(Ways) : 1;
  logic clock = 0, reset = 1, write_valid = 0;
  always #5 clock = ~clock;
  logic [SetBits-1:0] read_set, read_next_set, write_set;
  logic [WordBits-1:0] read_focus_word;
  logic read_line = 0;
  logic [WayBits-1:0] read_way = 0;
  logic [WordBits-1:0] write_word;
  logic [WayBits-1:0] write_way;
  logic [31:0] read_data[Ways][Words];
  logic [63:0] write_data;
  logic write_pair = 0;
  logic [SetBits-1:0] read_index[Ways][Words];
  logic read_valid[Ways][Words];
  logic [31:0] expected[Ways][Words][Sets];
  bit known[Ways][Words][Sets];
  int unsigned rng = 1, seed = 1, checks = 0, writes = 0, collisions = 0;
  rapt_l1i_data #(
      .SetBits(SetBits),
      .WordBits(WordBits),
      .Ways(Ways)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .*
  );
  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  task automatic step;
    @(posedge clock);
    #1;
    for (int way = 0; way < Ways; way++)
      for (int word_idx = 0; word_idx < Words; word_idx++) begin
        bit requested, write_collision, line_read;
        int expected_set, chunk_distance;
        if (WordBits >= 3) begin
          line_read = read_line && Words / 8 <= Ways;
          chunk_distance = (word_idx / 2 - (int'(read_focus_word) / 4) * 2 + Words / 2)
              % (Words / 2);
          requested = chunk_distance < 4 || (line_read && way == int'(read_way));
          expected_set = line_read || word_idx / 4 == int'(read_focus_word) / 4
              ? int'(read_set) : int'(read_next_set);
        end else begin
          line_read = 0;
          requested = 1;
          expected_set = word_idx == int'(read_focus_word) ? int'(read_set) : int'(read_next_set);
        end
        write_collision = write_valid && int'(write_way) == way
            && (WordBits >= 3 ? int'(write_word) / 2 == word_idx / 2
                              : int'(write_word) == word_idx);
        if ((reset || !requested || write_collision) && read_valid[way][word_idx])
          $fatal(1, "unowned/reset/write-blocked data published");
        if (!reset && !write_valid && requested && (!line_read || way == int'(read_way))
            && !read_valid[way][word_idx])
          $fatal(1, "requested read missing without a write conflict");
        if (read_valid[way][word_idx]) begin
          if (read_index[way][word_idx] !== SetBits'(expected_set))
            $fatal(1, "read index ownership lost");
          if (known[way][word_idx][expected_set]) begin
            if (read_data[way][word_idx] !== expected[way][word_idx][expected_set])
              $fatal(
                  1,
                  "torn/stale word way=%0d word=%0d set=%0d got=%h expected=%h",
                  way,
                  word_idx,
                  expected_set,
                  read_data[way][word_idx],
                  expected[way][word_idx][expected_set]
              );
            checks++;
          end
        end
      end
    // SRAM storage is not reset; writes during reset still update its bytes.
    if (write_valid) begin
      expected[write_way][write_word][write_set] =
          WordBits >= 3 && write_word[0] ? write_data[63:32] : write_data[31:0];
      if (write_pair) begin
        expected[write_way][write_word + 1][write_set] = write_data[63:32];
        known[write_way][write_word + 1][write_set] = 1;
      end
      known[write_way][write_word][write_set] = 1;
      writes++;
      if (write_set == read_set || write_set == read_next_set) collisions++;
    end
  endtask
  initial begin
    if ($value$plusargs("SEED=%d", seed)) begin
    end
    if (seed == 0) $fatal(1, "zero xorshift seed");
    rng=seed;
    write_way=0;
    write_word=0;
    write_set=0;
    write_data=0;
    read_focus_word=0;
    read_set = 0;
    read_next_set = 0;
    step();
    reset = 0;
    for (int way = 0; way < Ways; way++)
    for (int word_idx = 0; word_idx < Words; word_idx++)
    for (int set_idx = 0; set_idx < Sets; set_idx++) begin
      write_valid=1;
      write_way=WayBits'(way);
      write_word=WordBits'(word_idx);
      write_set=SetBits'(set_idx);
      write_data = {random_word(), random_word()};
      read_set = SetBits'(set_idx);
      read_next_set = SetBits'(set_idx);
      step();
    end
    write_valid = 0;
    for (int mode = 0; mode < 2; mode++)
    for (int focus = 0; focus < Words; focus++)
    for (int set_idx = 0; set_idx < Sets; set_idx++) begin
      read_line = 1'(mode);
      read_way = WayBits'((focus + set_idx) % Ways);
      read_focus_word = WordBits'(focus);
      read_set = SetBits'(set_idx);
      read_next_set = SetBits'(set_idx + 1);
      step();
    end
    for (int cycle = 0; cycle < 20000; cycle++) begin
      reset = (cycle % 127) == 0;
      read_set = SetBits'(random_word());
      read_next_set = SetBits'(random_word());
      read_focus_word = WordBits'(random_word());
      read_line = 1'(random_word());
      read_way = WayBits'(random_word() % Ways);
      write_valid=(random_word()&3)!=0;
      write_way=WayBits'(random_word()%Ways);
      write_word=WordBits'(random_word());
      write_pair = WordBits >= 4 && 1'(random_word());
      if (write_pair) write_word[0] = 1'b0;
      write_set=cycle[0] ? read_set : SetBits'(random_word());
      write_data = {random_word(), random_word()};
      step();
    end
    $display(
        "PASS: L1I data integrity ways=%0d words=%0d sets=%0d seed=%0d checks=%0d writes=%0d collisions=%0d",
        Ways, Words, Sets, seed, checks, writes, collisions);
    $finish;
  end
endmodule

// ---- tb_l1i_fdip_translation ----
module tb_l1i_fdip_translation;
  localparam bit L2Tlb = 0;
  `include "tb_l1i_epoch_tasks.svh"
  localparam logic [XLEN-1:0] Va = XLEN'('h4000_0000), Pa = XLEN'('h8000_0000);
  localparam logic [XLEN-1:0] Offset = XLEN'('h10c0);
  int walks, buses, target_reads, beats;
  logic [XLEN-1:0] observed_target;
  bit monitor, return_beat;
  always @(posedge clock) begin
    if (monitor && !reset) begin
      if (return_beat) beats--;
      if (l1i_bus.arvalid && l1i_bus.rready) begin
        if (l1i_bus.ar_ptw) walks++;
        else begin
          buses++;
          if (l1i_bus.araddr[XLEN-1:6] == observed_target[XLEN-1:6]) target_reads++;
          beats += l1i_bus.arburst ? 8 : 1;
          if (l1i_bus.araddr[XLEN-1:6] != Pa[XLEN-1:6]
              && l1i_bus.araddr[XLEN-1:6] != observed_target[XLEN-1:6])
            $fatal(1, "unexpected speculative address %h", l1i_bus.araddr);
        end
      end
    end
  end

  task automatic run_case(input bit translated, permitted, cached);
    logic [XLEN-1:0] target;
    reset = 1;
    monitor = 0;
    return_beat = 0;
    init_inputs();
    ifu_l1i.pc = translated ? Va : Pa;
    ifu_l1i.fdip_valid = 0;
    target = cached ? ifu_l1i.pc + Offset : XLEN'('h0100_00c0);
    observed_target = cached ? Pa + Offset : target;
    csr_bcast.immu_en = translated;
    l1i_bus.burst_capable = XLEN == 64;
    // Limit S-mode execution to the first physical page when target is denied.
    if (!permitted) begin
      pmp_state.pmp_mode_napot[0] = 0;
      pmp_state.pmp_mode_tor[0] = 1;
      pmp_state.pmp_raw_addr[0] = (Pa + 4096) >> 2;
    end
    tick(4);
    walks = 0;
    buses = 0;
    beats = 0;
    target_reads = 0;
    monitor = 1;
    reset = 0;
    if (translated) begin
      wait_for_ptw_request("demand translation missing");
      accept_ptw_request();
      return_ptw_pte(XLEN'(32'h2000004b));
    end
    l1i_bus.rready = 1;
    for (int i = 0; i < 80 && buses == 0; i++) tick(1);
    check(buses != 0, "demand refill missing");
    ifu_l1i.fdip_pc = target;
    ifu_l1i.fdip_valid = 1;
    tick(1);
    ifu_l1i.fdip_valid = 0;
    tick(8);
    if (XLEN == 64 && permitted && cached)
      check(target_reads == 1, "cross-page AR did not overlap the stalled demand burst");
    for (int i = 0; i < 140; i++) begin
      return_beat = beats > 0;
      l1i_bus.rvalid = return_beat;
      l1i_bus.rdata = XLEN'(64'h0001000100010001);
      tick(1);
    end
    check(walks == int'(translated), "a speculative target started a walk");
    check((target_reads > 0) == (permitted && cached), "target translation or PMP permission");
    check(ifu_l1i.valid && !ifu_l1i.trap && ifu_l1i.pc == (translated ? Va : Pa),
          "prefetch changed the held demand");
  endtask

  // Populate a separate 4 KiB leaf through demand translation. Its physical
  // page is deliberately unrelated to the demand mapping; U cannot be reused by S.
  task automatic cached_leaf(input bit user_leaf);
    localparam logic [XLEN-1:0] TargetVa = XLEN'('h2000_0000);
    localparam logic [XLEN-1:0] TargetPa = Pa + XLEN'('h0080_0000);
    reset = 1;
    monitor = 0;
    return_beat = 0;
    init_inputs();
    csr_bcast.priv = user_leaf ? `RAPT_PRIV_U : `RAPT_PRIV_S;
    ifu_l1i.pc = TargetVa;
    ifu_l1i.fdip_valid = 0;
    tick(4);
    reset = 0;
    for (int level = (XLEN == 64 ? 2 : 1); level >= 0; level--) begin
      wait_for_ptw_request("cached 4 KiB target walk");
      accept_ptw_request();
      if (level == 0) return_ptw_pte((TargetPa >> 2) | (user_leaf ? XLEN'('h5b) : XLEN'('h4b)));
      else return_ptw_pte(((Pa + XLEN'(4096 * level)) >> 2) | XLEN'(1));
    end
    for (int i = 0; i < 40 && !dut.tlb_hit; i++) tick(1);
    check(dut.tlb_hit, "4 KiB target not cached");
    csr_bcast.priv = `RAPT_PRIV_S;
    cmu_bcast.flush_pipe = 1;
    ifu_l1i.pc = Va;
    tick(1);
    cmu_bcast.flush_pipe = 0;
    wait_for_ptw_request("separate demand walk");
    accept_ptw_request();
    return_ptw_pte(XLEN'(32'h2000004b));
    observed_target = TargetPa + XLEN'('hc0);
    target_reads = 0;
    buses = 0;
    beats = 0;
    walks = 0;
    monitor = 1;
    l1i_bus.rready = 1;
    l1i_bus.burst_capable = XLEN == 64;
    for (int i = 0; i < 40 && buses == 0; i++) tick(1);
    ifu_l1i.fdip_pc = TargetVa + XLEN'('hc0);
    ifu_l1i.fdip_valid = 1;
    tick(1);
    ifu_l1i.fdip_valid = 0;
    for (int i = 0; i < 120; i++) begin
      return_beat = beats > 0;
      l1i_bus.rvalid = return_beat;
      l1i_bus.rdata = XLEN'(64'h0001000100010001);
      tick(1);
    end
    check(walks == 0 && !ifu_l1i.trap, "speculation caused a walk or demand exception");
    check((target_reads != 0) == (!user_leaf && `RAPT_ITLB_ENTRIES > 4),
          "cached target lookup ignored physical mapping or execute privilege");
  endtask

  task automatic burst_recovery(input bit error, invalidate);
    reset = 1;
    monitor = 0;
    return_beat = 0;
    init_inputs();
    csr_bcast.immu_en = 0;
    ifu_l1i.pc = Pa;
    ifu_l1i.fdip_valid = 0;
    l1i_bus.burst_capable = 1;
    tick(4);
    reset = 0;
    observed_target = Pa + Offset;
    target_reads = 0;
    buses = 0;
    walks = 0;
    beats = 0;
    monitor = 1;
    l1i_bus.rready = 1;
    for (int i = 0; i < 40 && buses == 0; i++) tick(1);
    ifu_l1i.fdip_pc = observed_target;
    ifu_l1i.fdip_valid = 1;
    tick(1);
    ifu_l1i.fdip_valid = 0;
    for (int i = 0; i < 40 && target_reads == 0; i++) tick(1);
    check(buses == 2 && beats == 16, "missing two accepted bursts");
    l1i_bus.rready = 0;
    for (int i = 0; i < 16; i++) begin
      return_beat = 1;
      l1i_bus.rvalid = 1;
      l1i_bus.rerr = error && i == 8;
      ifu_l1i.invalid = invalidate && i == 3;
      l1i_bus.rdata = i < 8 ? XLEN'(64'h0010009300100093) : XLEN'(64'h0020011300200113);
      tick(1);
      check(!ifu_l1i.trap, "speculative bus error became a demand trap");
    end
    l1i_bus.rvalid = 0;
    return_beat = 0;
    ifu_l1i.pc = observed_target;
    tick(8);
    check(beats == 0 && dut.cache_pending == 0, "overlapping reads did not drain");
    check(ifu_l1i.valid == (!error && !invalidate), "failed or invalidated target became a hit");
    if (ifu_l1i.valid) check(ifu_l1i.inst_n0 == 32'h00200113, "wrong burst supplied target data");
  endtask

  initial begin
    cached_leaf(0);
    cached_leaf(1);
    if (XLEN == 64) begin
      burst_recovery(0, 0);
      burst_recovery(1, 0);
      burst_recovery(0, 1);
    end
    run_case(1, 1, 1);
    run_case(1, 1, 0);
    run_case(1, 0, 1);
    run_case(0, 0, 1);
    run_case(0, 1, 0);
    $display("PASS: translated and Bare FDIP RV%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l1i_invalidate_pending ----
module tb_l1i_invalidate_pending #(
    parameter int Ways = `RAPT_L1I_N_WAYS
);
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i #(
      .L1I_N_WAYS(Ways)
  ) dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .*,
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc()
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  `include "tb_common.svh"
  typedef struct packed {
    logic [XLEN-1:0] data;
    logic error;
  } response_t;
  response_t pending[$], response;
  logic permit_response = 0, new_epoch = 0, old_error = 0;
  logic code_changed;
  int accepted = 0, returned = 0;
  localparam logic [31:0] OldInst = 32'h00100513, NewInst = 32'h00200513;
  assign l1i_bus.rready = l1i_bus.arvalid;
  always @(posedge clock) begin
    if (!reset && l1i_bus.arvalid && l1i_bus.rready) begin
      logic [31:0] inst;
      check(!l1i_bus.ar_ptw, "unexpected PTW in Bare fixture");
      inst = (new_epoch && code_changed) ? NewInst : OldInst;
      response.data = XLEN == 64 ? XLEN'({2{inst}}) : XLEN'(inst);
      response.error=!new_epoch && old_error;
      pending.push_back(response);
      accepted++;
    end
  end
  always @(negedge clock) begin
    l1i_bus.rvalid=0;
    l1i_bus.rerr=0;
    if (!reset && permit_response && pending.size() != 0) begin
      response=pending.pop_front();
      l1i_bus.rdata=response.data;
      l1i_bus.rerr=response.error;
      l1i_bus.rvalid=1;
      returned++;
    end
  end
  task automatic scenario(input bit error_response, input bit same_cycle, input int cancel_mode);
    bit seen;
    begin
      reset=1;
      permit_response=0;
      new_epoch=0;
      code_changed=0;
      old_error=error_response;
      pending.delete();
      accepted=0;
      returned=0;
      init_cmu_bcast_defaults();
      init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
      init_pmp_state_defaults(1);
      ifu_l1i.pc=XLEN'('h80000000);
      ifu_l1i.consumed=0;
      ifu_l1i.cancel=0;
      ifu_l1i.invalid=0;
      ifu_l1i.prefetch_valid=0;
      ifu_l1i.prefetch_pc=0;
      l1i_bus.rdata=0;
      l1i_bus.ptw_rerr=0;
      l1i_bus.ptw_rvalid=0;
      tick(4);
      reset = 0;
      repeat (30) begin
        if (accepted != 0) break;
        tick(1);
      end
      check(accepted != 0 && returned == 0, "no delayed old request captured");
      // Model real FENCE.I broadcast: instruction invalidation plus pipeline
      // flush at the same PC. The old request remains owned and must drain.
      ifu_l1i.invalid=cancel_mode==0 || cancel_mode==3;
      cmu_bcast.flush_pipe=cancel_mode==1 || cancel_mode==3;
      cmu_bcast.flush_redirect=cancel_mode==2;
      // A flush changes the consumer, not memory contents. Only FENCE.I
      // permits this fixture to publish changed instructions at the same PA.
      code_changed=cancel_mode==0 || cancel_mode==3;
      new_epoch=1;
      permit_response=same_cycle;
      tick(1);
      check(!ifu_l1i.valid, "invalidation exposed a valid old instruction");
      ifu_l1i.invalid=0;
      cmu_bcast.flush_pipe=0;
      cmu_bcast.flush_redirect=0;
      if (!same_cycle) begin
        repeat (5) begin
          check(!ifu_l1i.valid, "pending invalidation exposed stale code");
          tick(1);
        end
        permit_response = 1;
      end
      seen = 0;
      repeat (100) begin
        #1;
        check(!ifu_l1i.trap, "orphan old error trapped new fetch");
        if (ifu_l1i.valid) begin
          check(ifu_l1i.inst_n0 == (code_changed ? NewInst : OldInst),
                "old response refilled code after invalidation");
          seen = 1;
        end
        tick(1);
      end
      check(seen && returned >= 1 && returned == accepted,
            "new fetch never completed after old drain");
      $display(
          "PASS INVALIDATE error=%0d collision=%0d mode=%0d XLEN=%0d requests=%0d responses=%0d",
          error_response, same_cycle, cancel_mode, XLEN, accepted, returned);
    end
  endtask
  initial begin
    for (int mode = 0; mode < 4; mode++) begin
      scenario(0, 0, mode);
      scenario(0, 1, mode);
      scenario(1, 0, mode);
      scenario(1, 1, mode);
    end
    $display("PASS: L1I invalidate pending response XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l1i_mapping_epoch ----
module tb_l1i_mapping_epoch #(
    parameter bit L2Tlb = 0,
    parameter bit InvalidateCache = 1
);
  localparam int PcWTest = `RAPT_PC_BITS_OF(`RAPT_XLEN);
  localparam int Levels  = `RAPT_XLEN == 64 ? 3 : 2;
  `include "tb_l1i_epoch_tasks.svh"

  task automatic new_root_result(input bit spaced_data);
    bit saw_refill, saw_instruction, take_ar, send_r;
    int outstanding, accepted, returned;
    begin
      for (int n = 0; n < Levels; n++) begin
        wait_for_ptw_request("new root walk did not restart");
        if (n == 0)
          check(l1i_bus.araddr == XLEN'('h80010000) + XLEN'(XLEN == 64 ? 8 : 'h400),
                "new translation used old page-table root");
        accept_ptw_request();
        return_ptw_pte(
            n==Levels-1 ? (XLEN'('h81000000)>>2)|XLEN'('h4b)
                                  : (XLEN'('h80030000)>>2)|XLEN'(1));
      end
      saw_refill = 0;
      repeat (30) begin
        #1;
        check(!ifu_l1i.trap, "cancelled PTE error escaped into new fetch");
        if (l1i_bus.arvalid && !l1i_bus.ar_ptw) begin
          check(l1i_bus.araddr == XLEN'('h81000000), "new fetch used stale physical mapping");
          saw_refill = 1;
          break;
        end
        tick(1);
      end
      check(saw_refill, "new mapped fetch did not reach refill");
      outstanding=0;
      accepted=0;
      returned=0;
      saw_instruction=0;
      // Complete the new refill through the real cache SRAM. Each address
      // handshake represents one 32-bit word, with its RV64 lane duplicated.
      for (int cycle = 0; cycle < 100; cycle++) begin
        take_ar = l1i_bus.arvalid;
        if (take_ar)
          check(
              !l1i_bus.ar_ptw && !l1i_bus.arburst
            && l1i_bus.araddr>=XLEN'('h81000000) && l1i_bus.araddr<XLEN'('h81000040),
              "new refill escaped the replacement physical line");
        send_r=outstanding>0 && (!spaced_data || cycle%4==0);
        l1i_bus.rready=1;
        l1i_bus.rvalid=send_r;
        l1i_bus.rdata=XLEN==64 ? XLEN'(64'h00200513_00200513) : XLEN'(32'h00200513);
        tick(1);
        outstanding += int'(take_ar) - int'(send_r);
        accepted += int'(take_ar);
        returned += int'(send_r);
        if (ifu_l1i.valid) begin
          check(!ifu_l1i.trap && ifu_l1i.inst_n0 == 32'h00200513,
                "replacement did not deliver the new instruction");
          saw_instruction = 1;
        end
      end
      l1i_bus.rready=0;
      l1i_bus.rvalid=0;
      check(saw_instruction && accepted > 0 && returned == accepted && outstanding == 0,
            "replacement instruction/refill did not finish");
    end
  endtask

  task automatic mapping_epoch(input int depth, input bit delayed, input int payload,
                               input bit spaced_data);
    logic [XLEN-1:0] old_pte;
    begin
      reset = 1;
      init_inputs();
      ifu_l1i.pc = XLEN'('h40000000);
      tick(4);
      reset = 0;
      tick(1);
      for (int n = 0; n < depth; n++) begin
        wait_for_ptw_request("old walk did not reach ancestor");
        accept_ptw_request();
        return_ptw_pte((XLEN'('h80020000) >> 2) | XLEN'('h21));
      end
      wait_for_ptw_request("old walk did not reach cancellation level");
      accept_ptw_request();
      csr_bcast.satp_ppn='h80010;
      cmu_bcast.fence_time=1;
      cmu_bcast.sfence_valid = 1;
      cmu_bcast.flush_pipe=1;
      if (delayed) begin
        tick(1);
        cmu_bcast.fence_time=0;
        cmu_bcast.sfence_valid = 0;
        cmu_bcast.flush_pipe=0;
        repeat (3) begin
          check(!l1i_bus.arvalid && !ifu_l1i.valid, "new translation overtook old PTE response");
          tick(1);
        end
      end
      case (payload)
        0:old_pte=(XLEN'('h80000000)>>2)|XLEN'('h6b);
        1:old_pte='0;
        default:old_pte=(XLEN'('h80020000)>>2)|XLEN'('h21);
      endcase
      l1i_bus.ptw_rerr = payload == 3;
      return_ptw_pte(old_pte);
      l1i_bus.ptw_rerr=0;
      cmu_bcast.fence_time=0;
      cmu_bcast.sfence_valid = 0;
      cmu_bcast.flush_pipe=0;
      check(!ifu_l1i.valid && !dut.tlb_hit, "old PTE became a new-epoch translation/result");
      new_root_result(spaced_data);
      $display("PASS MAPPING EPOCH XLEN=%0d depth=%0d delayed=%0d payload=%0d spaced_data=%0d",
               XLEN, depth, delayed, payload, spaced_data);
    end
  endtask
  task automatic data_epoch(input bit old_error, input bit delayed, input bit spaced_data);
    bit saw_old_request;
    begin
      reset = 1;
      init_inputs();
      ifu_l1i.pc = XLEN'('h40000000);
      tick(4);
      reset = 0;
      tick(1);
      wait_for_ptw_request("old mapping did not start");
      accept_ptw_request();
      return_ptw_pte((XLEN'('h80000000) >> 2) | XLEN'('h4b));
      saw_old_request = 0;
      repeat (30) begin
        #1;
        if (l1i_bus.arvalid && !l1i_bus.ar_ptw) begin
          check(l1i_bus.araddr == XLEN'('h80000000) && !l1i_bus.arburst,
                "old mapping did not request its own data word");
          saw_old_request = 1;
          break;
        end
        tick(1);
      end
      check(saw_old_request, "old data request was not staged");
      l1i_bus.rready = 1;
      tick(1);
      l1i_bus.rready=0;
      csr_bcast.satp_ppn='h80010;
      cmu_bcast.fence_time=1;
      cmu_bcast.sfence_valid = 1;
      cmu_bcast.flush_pipe=1;
      ifu_l1i.invalid=InvalidateCache;
      if (delayed) begin
        tick(1);
        cmu_bcast.fence_time=0;
        cmu_bcast.sfence_valid = 0;
        cmu_bcast.flush_pipe=0;
        ifu_l1i.invalid=0;
        repeat (3) begin
          check(!l1i_bus.arvalid && !ifu_l1i.valid, "new mapping overtook old data response");
          tick(1);
        end
      end
      l1i_bus.rdata=XLEN==64 ? XLEN'(64'h00100513_00100513) : XLEN'(32'h00100513);
      l1i_bus.rvalid=1;
      l1i_bus.rerr=old_error;
      tick(1);
      l1i_bus.rvalid=0;
      l1i_bus.rerr=0;
      cmu_bcast.fence_time=0;
      cmu_bcast.sfence_valid = 0;
      cmu_bcast.flush_pipe=0;
      ifu_l1i.invalid=0;
      check(!ifu_l1i.valid, "cancelled data escaped as new instruction or exception");
      new_root_result(spaced_data);
      $display("PASS DATA EPOCH XLEN=%0d old_error=%0d delayed=%0d spaced_data=%0d", XLEN,
               old_error, delayed, spaced_data);
    end
  endtask

  task automatic fill_fetch(input int vpn, input int owner, input bit global_bit);
    ifu_l1i.pc = PcWTest'(vpn << 12);
    csr_bcast.satp_asid = 9'(owner);
    cmu_bcast.flush_pipe = 0;
    wait_for_ptw_request("micro-TLB test did not walk");
    accept_ptw_request();
    return_ptw_pte((XLEN'('h80000000) >> 2) | (global_bit ? XLEN'('h6b) : XLEN'('h4b)));
    for (int n = 0; n < 32 && !dut.itlb_fill_valid; n++) tick(1);
    check(dut.itlb_fill_valid, "walk did not produce an ITLB fill");
    tick(1);
    check(dut.tlb_hit && dut.l1_tlb_hit, "micro-TLB missed on the backing fill edge");
    cmu_bcast.flush_pipe = 1;
    tick(1);
  endtask

  task automatic probe_fetch(input int vpn, input int owner, input bit expected);
    ifu_l1i.pc = PcWTest'(vpn << 12);
    csr_bcast.satp_asid = 9'(owner);
    #1;
    check(dut.tlb_hit == expected && dut.l1_tlb_hit == expected,
          "ITLB/micro-TLB survivor mismatch");
  endtask

  task automatic selective_fetch;
    int parent, child;
    reset = 1;
    init_inputs();
    tick(3);
    reset = 0;
    parent = $urandom_range(1, 255);
    child = parent + 256;
    // Each supplied PTE is a root-level leaf. The global and local mappings
    // must occupy distinct leaf ranges even with 1 GiB Sv39 pages.
    fill_fetch('h100, parent, 0);
    fill_fetch('h40100, parent, 0);
    fill_fetch('h80100, child, 0);
    fill_fetch('hc0100, child, 1);
    csr_bcast.satp_asid = 9'(parent);
    ifu_l1i.pc = PcWTest'('h40101000);
    #1;
    check(dut.l1_tlb_hit && dut.l1_itlb_ptag == (XLEN - 10)'('h80101),
          "adjacent subpage missed L1 or returned the fill page PPN");
    cmu_bcast.sfence_all_vpn = 1;
    cmu_bcast.sfence_all_asid = 0;
    cmu_bcast.sfence_valid = 1;
    cmu_bcast.sfence_asid = 9'(child);
    tick(1);
    cmu_bcast.sfence_valid = 0;
    probe_fetch('h100, parent, 1);
    probe_fetch('h40100, parent, 1);
    probe_fetch('h80100, child, 0);
    probe_fetch('hc0100, parent, 1);
    cmu_bcast.sfence_all_vpn = 0;
    cmu_bcast.sfence_vpn = 'h40101;
    cmu_bcast.sfence_asid = 9'(parent);
    cmu_bcast.sfence_valid = 1;
    tick(1);
    cmu_bcast.sfence_valid = 0;
    probe_fetch('h100, parent, 1);
    probe_fetch('h40100, parent, 0);
    probe_fetch('hc0100, parent, 1);

    // A live ASID change during a delayed I walk must discard its result.
    ifu_l1i.pc = PcWTest'('h40500000);
    cmu_bcast.flush_pipe = 0;
    wait_for_ptw_request("context change test did not walk");
    accept_ptw_request();
    csr_bcast.satp_asid = 9'(child);
    tick(1);
    return_ptw_pte((XLEN'('h80000000) >> 2) | XLEN'('h4b));
    cmu_bcast.flush_pipe = 1;
    tick(3);
    probe_fetch('h40500, child, 0);
    probe_fetch('h40500, parent, 0);
  endtask

  initial begin
    if (`RAPT_SFENCE_SELECTIVE && `RAPT_ITLB_ENTRIES > 4) selective_fetch();
    for (int depth = 0; depth < Levels; depth++)
    for (int delayed = 0; delayed < 2; delayed++)
    for (int payload = 0; payload < 4; payload++)
    for (int spaced = 0; spaced < 2; spaced++)
    mapping_epoch(depth, 1'(delayed), payload, 1'(spaced));
    for (int old_error = 0; old_error < 2; old_error++)
    for (int delayed = 0; delayed < 2; delayed++)
    for (int spaced = 0; spaced < 2; spaced++) data_epoch(1'(old_error), 1'(delayed), 1'(spaced));
    $display(
        "PASS: integrated L1I mapping epoch, old PTE drain, new root and delivered instruction XLEN=%0d",
        XLEN);
    $finish;
  end
endmodule

// ---- tb_l1i_nru ----
module tb_l1i_nru;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Ways = 4;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i #(
      .L1I_LEN(2),
      .L1I_LINE_LEN(2),
      .L1I_N_WAYS(Ways),
      .CacheLru(0)
  ) dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc(),
      .*
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  logic [XLEN-1:0] requests[$];
  logic [XLEN-1:0] response_addr;
  function automatic logic [31:0] word_at(input logic [XLEN-1:0] addr);
    // Both halfwords start a 32-bit instruction, including a crossing PC.
    return 32'h00130013 | ((32'(addr) & 32'hffc0) << 16);
  endfunction
  assign l1i_bus.rready = 1;
  always @(posedge clock) begin
    if (!reset && l1i_bus.arvalid && l1i_bus.rready) begin
      assert (!l1i_bus.ar_ptw)
      else $fatal(1, "unexpected page walk");
      requests.push_back(l1i_bus.araddr);
    end
  end
  always @(negedge clock) begin
    l1i_bus.rvalid = 0;
    if (!reset && requests.size() != 0) begin
      response_addr = requests.pop_front();
      l1i_bus.rdata  = XLEN'(word_at(response_addr)) << ((XLEN == 64 && response_addr[2]) ? 32 : 0);
      l1i_bus.rvalid = 1;
    end
  end
  task automatic fetch(input logic [XLEN-1:0] pc);
    logic [31:0] expected_inst;
    logic [31:0] first_word, second_word;
    bit seen;
    @(negedge clock);
    ifu_l1i.pc = pc;
    first_word = word_at(pc & ~XLEN'(3));
    second_word = word_at((pc & ~XLEN'(3)) + XLEN'(4));
    expected_inst = pc[1] ? {second_word[15:0], first_word[31:16]} : first_word;
    seen = 0;
    for (int cycle = 0; cycle < 100; cycle++) begin
      @(posedge clock);
      if (ifu_l1i.valid) begin
        assert (!ifu_l1i.trap && ifu_l1i.inst_n0 == expected_inst)
        else $fatal(1, "fetch data or exception mismatch pc=%h", pc);
        seen = 1;
      end
      if (seen && dut.l1i_state == 3'b000 && !dut.install_valid_q) begin
        // Let rec_addr catch up and sample an accepted hit before inspecting history.
        repeat (2) @(negedge clock);
        return;
      end
    end
    $fatal(1, "fetch timed out pc=%h", pc);
  endtask
  task automatic victim(input int expected_way);
    assert (dut.fill_victims[0] == 2'(expected_way))
    else $fatal(1, "NRU victim got=%0d expected=%0d", dut.fill_victims[0], expected_way);
  endtask
  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = 'h80000000;
    ifu_l1i.consumed = 1;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    l1i_bus.rvalid = 0;
    l1i_bus.rdata = 0;
    l1i_bus.rerr = 0;
    l1i_bus.ptw_rvalid = 0;
    l1i_bus.ptw_rerr = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    for (int way = 0; way < Ways; way++) fetch(XLEN'('h80000000 + way * 64));
    victim(0);
    fetch('h80000000);
    victim(1);
    fetch('h80000040);
    victim(2);
    // A resident word held at the IFU interface must stay cold until the
    // receiver accepts it, even after the cache has seen its PC for a cycle.
    ifu_l1i.consumed = 0;
    ifu_l1i.pc = 'h80000080;
    repeat (4) @(negedge clock);
    assert (ifu_l1i.valid && !ifu_l1i.trap)
    else $fatal(1, "held fetch did not produce a cache hit");
    victim(2);
    ifu_l1i.consumed = 1;
    fetch('h80000080);
    victim(0);
    // The fifth conflicting line evicts the cold way, preserving live data.
    fetch('h80000100);
    assert (dut.hit_way_sel == 0)
    else $fatal(1, "NRU replacement was not used");
    fetch('h800000c0);
    // Cross-line instruction and both line touches must remain functional.
    fetch('h8000010e);
    assert (dut.g_replacement.g_nru.u_policy.initialized[1])
    else $fatal(1, "cross-line NRU history missing");
    // fence.i invalidates history as well as tag/word liveness.
    ifu_l1i.invalid = 1;
    @(negedge clock);
    assert (dut.g_replacement.g_nru.u_policy.initialized == 0)
    else $fatal(1, "fence.i retained replacement history");
    ifu_l1i.invalid = 0;
    fetch('h80000000);
    assert (dut.hit_way_sel == 0)
    else $fatal(1, "invalid way priority after fence.i");
    $display("PASS: L1I NRU conflict, epoch renewal, cross-line fetch and fence.i");
    $finish;
  end
endmodule

// ---- tb_l1i_partial_window ----
module tb_l1i_partial_window;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i #(
      .L1I_LEN(2),
      .L1I_LINE_LEN(4),
      .L1I_N_WAYS(4),
      .CacheLru(0)
  ) dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc(),
      .*
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  logic [XLEN-1:0] requests[$], response_addr;
  localparam logic [XLEN-1:0] BurstBase = XLEN'(32'h80000200);
  localparam logic [XLEN-1:0] FaultBase = XLEN'(32'h80000480);
  int target_bursts, fault_bursts;
  bit hold_tail, inject_error;
  function automatic logic [31:0] word_at(input logic [XLEN-1:0] addr);
    // Both halfwords begin a 32-bit instruction, including at sector end.
    return {addr[15:2], 2'b11, 16'h0013};
  endfunction
`ifdef RAPT_FETCH_LOOKAHEAD
`ifdef RAPT_FETCH_WIDE
  localparam int Last = 4;
`else
  localparam int Last = 2;
`endif
  logic [Last:2] look_valid, sram_ready, pair_seen = '0;
  logic [31:0] look_word[2:Last];
  assign {look_valid[2], look_word[2]} = {ifu_l1i.inst_n2_valid, ifu_l1i.inst_n2};
  assign sram_ready[2] = dut.hit_n2 && dut.sram_n2_ready;
`ifdef RAPT_FETCH_WIDE
  assign {look_valid[3], look_word[3]} = {ifu_l1i.inst_n3_valid, ifu_l1i.inst_n3};
  assign {look_valid[4], look_word[4]} = {ifu_l1i.inst_n4_valid, ifu_l1i.inst_n4};
  assign sram_ready[3] = dut.hit_n3 && dut.sram_n3_ready;
  assign sram_ready[4] = dut.hit_n4 && dut.sram_n4_ready;
`endif
  always @(posedge clock) begin
    if (ifu_l1i.pc == BurstBase && dut.burst_inflight_q) begin
      for (int n = 2; n <= Last; n++) begin
        if (look_valid[n]) begin
          assert (look_word[n] == word_at(BurstBase + XLEN'(4 * n)))
          else $fatal(1, "wrong paired refill word in lane %0d", n);
          if (!sram_ready[n]) pair_seen[n] = 1;
        end
      end
    end
  end
`endif
  assign l1i_bus.rready = 1;
  always @(posedge clock) begin
    if (reset) begin
      target_bursts = 0;
      fault_bursts = 0;
    end else if (l1i_bus.arvalid && l1i_bus.rready) begin
      assert (!l1i_bus.ar_ptw)
      else $fatal(1, "unexpected page walk");
      if (l1i_bus.arburst) begin
        assert (l1i_bus.arburst64 && l1i_bus.araddr[5:0] == 0)
        else $fatal(1, "expected an aligned 64-byte refill");
        if (l1i_bus.araddr == BurstBase) target_bursts++;
        if (l1i_bus.araddr == FaultBase) fault_bursts++;
        for (int beat = 0; beat < 8; beat++) requests.push_back(l1i_bus.araddr + XLEN'(8 * beat));
      end else requests.push_back(l1i_bus.araddr);
    end
  end
  always @(negedge clock) begin
    l1i_bus.rvalid = 0;
    l1i_bus.rerr = 0;
    if (!reset && requests.size() != 0 && !(hold_tail && requests[0] == FaultBase + 24)) begin
      response_addr = requests.pop_front();
      l1i_bus.rerr = inject_error && response_addr == FaultBase + 56;
      if (l1i_bus.burst_capable)
        l1i_bus.rdata = XLEN'({word_at(response_addr + XLEN'(4)), word_at(response_addr)});
      else if (XLEN == 64 && response_addr[2]) l1i_bus.rdata = XLEN'(word_at(response_addr)) << 32;
      else l1i_bus.rdata = XLEN'(word_at(response_addr));
      l1i_bus.rvalid = 1;
    end
  end
  task automatic fetch(input logic [XLEN-1:0] pc);
    logic [31:0] first_word, second_word, expected_inst;
    bit seen;
    @(negedge clock);
    ifu_l1i.pc = pc;
    first_word = word_at(pc & ~XLEN'(3));
    second_word = word_at((pc & ~XLEN'(3)) + XLEN'(4));
    expected_inst = pc[1] ? {second_word[15:0], first_word[31:16]} : first_word;
    seen = 0;
    for (int cycle = 0; cycle < 100; cycle++) begin
      @(posedge clock);
      if (ifu_l1i.valid) begin
        assert (!ifu_l1i.trap && ifu_l1i.inst_n0 == expected_inst)
        else $fatal(1, "partial-line instruction mismatch pc=%h", pc);
        seen = 1;
      end
      if (seen && dut.l1i_state == 3'b000 && !dut.install_valid_q) begin
        repeat (3) @(negedge clock);
        return;
      end
    end
    $fatal(1, "partial-line fetch stalled pc=%h", pc);
  endtask
  task automatic expect_burst_hit(input logic [XLEN-1:0] pc);
    @(negedge clock);
    ifu_l1i.pc = pc;
    for (int cycle = 0; cycle < 80; cycle++) begin
      @(posedge clock);
      if (ifu_l1i.valid && dut.burst_inflight_q) begin
        assert (!ifu_l1i.trap && ifu_l1i.inst_n0 == word_at(pc))
        else $fatal(1, "wrong hit under refill pc=%h", pc);
        return;
      end
    end
    $fatal(1, "no hit while demand burst tail held pc=%h", pc);
  endtask
  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = 'h80000000;
    ifu_l1i.consumed = 1;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    l1i_bus.rvalid = 0;
    l1i_bus.burst_capable = 0;
    l1i_bus.rdata = 0;
    l1i_bus.ptw_rvalid = 0;
    l1i_bus.ptw_rerr = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    // The target line occupies way one. Only its first eight-word sector
    // is present when a split instruction needs the missing second sector.
    fetch('h80000000);
    fetch('h80000100);
    assert (dut.hit_way_sel == 1)
    else $fatal(1, "target did not occupy a nondefault way");
    fetch('h8000011e);
    fetch('h80000120);
    fetch('h8000013e);
    fetch('h80000140);
    if (XLEN == 64) begin
      l1i_bus.burst_capable = 1;
      // Hold a demand on the first pair through the last beat. All sixteen
      // words must be present once that beat passes the install register.
      fork
        fetch(BurstBase);
        begin
          bit last_seen;
          for (int cycle = 0; cycle < 100 && !last_seen; cycle++) begin
            @(posedge clock);
            last_seen = l1i_bus.rvalid && response_addr == BurstBase + 56;
          end
          assert (last_seen)
          else $fatal(1, "last burst beat did not arrive");
          @(posedge clock);
          @(negedge clock);
          assert (&dut.valid_curr[dut.hit_way_sel])
          else $fatal(1, "last burst beat left word holes in the demand line");
        end
      join
`ifdef RAPT_FETCH_LOOKAHEAD
      assert (&pair_seen)
      else $fatal(1, "missing paired refill bypass in lanes %b", ~pair_seen);
`endif
      for (int word_idx = 0; word_idx < 16; word_idx++) fetch(BurstBase + XLEN'(4 * word_idx));
      assert (target_bursts == 1)
      else $fatal(1, "installed line required %0d bursts", target_bursts);
      // Hold one demand burst after its critical words arrive. Switch to a
      // resident line, then fail the final beat of the outstanding burst.
      hold_tail = 1;
      inject_error = 1;
      expect_burst_hit(FaultBase);
      expect_burst_hit(BurstBase);
      @(negedge clock);
      hold_tail = 0;
      fetch(BurstBase);
      inject_error = 0;
      fetch(FaultBase + 60);
      assert (fault_bursts == 2 && (&dut.valid_curr[dut.hit_way_sel]))
      else $fatal(1, "failed speculative beat was not retried by demand");
    end
    $display("PASS: partial nondefault-way sector and cross-line fetch progress");
    $finish;
  end
endmodule

// ---- tb_l1i_reset_dominance ----
// Reach refill state through the real request path; drive DUT inputs only.
module tb_l1i_reset_dominance;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0;
  logic reset = 1;
  always #5 clock = ~clock;

  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc(),
      .*
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"

  task automatic check(input logic condition, input string message);
    if (condition !== 1'b1) $fatal(1, "FAIL: %s XLEN=%0d", message, XLEN);
  endtask

  task automatic tick;
    @(posedge clock);
    #1;
  endtask

  task automatic init_inputs;
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = $bits(ifu_l1i.pc)'('h80000000);
    ifu_l1i.consumed = 0;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    // Backpressure leaves a real miss in RD_0 without an accepted read.
    l1i_bus.rready = 0;
    l1i_bus.rdata = 0;
    l1i_bus.rvalid = 0;
    l1i_bus.rerr = 0;
    l1i_bus.ptw_rerr = 0;
    l1i_bus.ptw_rvalid = 0;
  endtask

  task automatic check_reset_controls(input string phase);
    check(dut.wait_invalid === 1'b0, {phase, ": wait_invalid"});
    check(dut.l1i_state === 3'b000, {phase, ": state"});
    check(dut.ifq_valid === '0, {phase, ": IFQ valid"});
    check(dut.cache_pending === '0, {phase, ": pending count"});
    check(l1i_bus.arvalid === 1'b0, {phase, ": bus valid"});
  endtask

  task automatic await_stalled_refill;
    repeat (80) begin
      tick();
      check(ifu_l1i.trap === 1'b0, "unexpected trap in Bare executable memory");
      if (l1i_bus.arvalid === 1'b1) begin
        check(l1i_bus.ar_ptw === 1'b0, "unexpected PTW");
        check(dut.l1i_state === 3'b010, "request is not an RD_0 refill");
        check(dut.cache_pending === '0, "backpressured read was accepted");
        return;
      end
    end
    $fatal(1, "FAIL: refill timeout XLEN=%0d", XLEN);
  endtask

  initial begin
    init_inputs();
    repeat (4) begin
      tick();
      check_reset_controls("cold reset");
    end
    @(negedge clock);
    reset = 0;
    await_stalled_refill();
    $display("REACHED_STALLED_REFILL XLEN=%0d state=%b", XLEN, dut.l1i_state);

    // Known 0/1 counterexample: old state RD_0 and invalid=1 must not override reset.
    @(negedge clock);
    reset = 1;
    ifu_l1i.invalid = 1;
    tick();
    check(dut.wait_invalid === 1'b0, "L1I_RESET_PRIORITY_NONIDLE");
    check_reset_controls("reset plus invalidation");
    tick();
    check_reset_controls("held reset plus invalidation");
    @(negedge clock);
    reset = 0;
    ifu_l1i.invalid = 0;
    await_stalled_refill();

    // A real cancellation sets the pending flag before reset clears it.
    @(negedge clock);
    ifu_l1i.invalid = 1;
    tick();
    check(dut.wait_invalid === 1'b1, "invalidation did not become pending");
    check(dut.l1i_state === 3'b000, "cancellation did not return to IDLE");
    @(negedge clock);
    reset = 1;
    ifu_l1i.invalid = 0;
    tick();
    check_reset_controls("reset with pending invalidation");
    @(negedge clock);
    reset = 0;
    await_stalled_refill();

    // Exercise the existing reset guards on the two pipeline recovery inputs.
    for (int mode = 0; mode < 2; mode++) begin
      @(negedge clock);
      reset = 1;
      cmu_bcast.flush_pipe = mode == 0;
      cmu_bcast.flush_redirect = mode == 1;
      tick();
      check_reset_controls("reset plus pipeline recovery");
      @(negedge clock);
      reset = 0;
      cmu_bcast.flush_pipe = 0;
      cmu_bcast.flush_redirect = 0;
      await_stalled_refill();
    end
    $display("PASS: L1I reset dominance XLEN=%0d", XLEN);
    $finish;
  end

  initial begin
    #20000;
    $fatal(1, "FAIL: test watchdog XLEN=%0d", XLEN);
  end
endmodule

// ---- tb_l1i_response_error ----
module tb_l1i_response_error #(
    parameter int Ways = `RAPT_L1I_N_WAYS
);
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i #(
      .L1I_N_WAYS(Ways)
  ) dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .*,
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc()
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  `include "tb_common.svh"
  typedef struct packed {
    logic [XLEN-1:0] data;
    logic error;
    logic walk;
  } response_t;
  response_t pending[$], response;
  logic permit_response = 0, inject_error = 0;
  int pattern = 0;
  bit line_end = 0;
  localparam int LineBytes = 4 << `RAPT_L1I_LINE_LEN;
  logic [XLEN-1:0] error_address, error_va;
  int accepted = 0, returned = 0;
  localparam logic [31:0] GoodInst = 32'h00100513;
  assign l1i_bus.rready = l1i_bus.arvalid;
  always @(posedge clock) begin
    if (!reset && l1i_bus.arvalid && l1i_bus.rready) begin
      check(!l1i_bus.arburst, "unexpected burst in fixture");
      response.walk = l1i_bus.ar_ptw;
      if (response.walk) begin
        response.error = 0;
        // Real Sv32/Sv39 walk: VA 0x40000000 maps to PA 0x80000000.
        if (l1i_bus.araddr == XLEN'(XLEN == 64 ? 'h81000008 : 'h81000400))
          response.data = (XLEN'('h81001000) >> 2) | XLEN'(1);
        // VA 0 points to a next-level table in a device region.
        else if (l1i_bus.araddr == XLEN'('h81000000))
          response.data = (XLEN'('h02000000) >> 2) | XLEN'(1);
        else if (XLEN == 64 && l1i_bus.araddr == XLEN'('h81001000))
          response.data = (XLEN'('h81002000) >> 2) | XLEN'(1);
        else begin
          check(l1i_bus.araddr == XLEN'(XLEN == 64 ? 'h81002000 : 'h81001000),
                "unexpected leaf PTE address");
          response.data = (XLEN'('h80000000) >> 2) | XLEN'('h4b);
        end
      end else begin
        response.error = inject_error && l1i_bus.araddr == error_address;
        if (pattern != 0) begin
          // At PC+2: either a 32-bit ADDI spanning words or a C.NOP wholly
          // inside the first word; the following-word error must distinguish them.
          // At a line end, the first word is the odd one.
          response.data=(l1i_bus.araddr[2] ^ line_end) ? XLEN'(32'h00010010)
                                  : (pattern==2 ? XLEN'(32'h00010001) : XLEN'(32'h05130001));
          if (XLEN == 64 && l1i_bus.araddr[2]) response.data = response.data << 32;
        end else begin
          response.data=XLEN==64 ? XLEN'({2{response.error ? 32'h00200513:GoodInst}})
                              : XLEN'(response.error ? 32'h00200513:GoodInst);
        end
        accepted++;
      end
      pending.push_back(response);
    end
  end
  always @(negedge clock) begin
    l1i_bus.rvalid=0;
    l1i_bus.rerr=0;
    l1i_bus.ptw_rvalid=0;
    if (!reset && pending.size() != 0 && (permit_response || pending[0].walk)) begin
      response=pending.pop_front();
      l1i_bus.rdata=response.data;
      l1i_bus.rerr=response.error;
      if (response.walk) l1i_bus.ptw_rvalid = 1;
      else begin
        l1i_bus.rvalid = 1;
        returned++;
      end
    end
  end
  task automatic scenario(input bit error_enabled, input bit speculative,
                          input int instruction_pattern = 0, input bit early = 0,
                          input bit translated = 0, input int cancel_mode = 0,
                          input bit at_line_end = 0);
    bit saw_instruction, saw_trap, cancelled;
    int accepted_before;
    begin
      reset=1;
      permit_response=0;
      inject_error=error_enabled;
      pattern=instruction_pattern;
      line_end = at_line_end;
      error_address=XLEN'('h80000000)+(pattern!=0 ? XLEN'(4) : speculative ? XLEN'(16):XLEN'(0));
      if (line_end) error_address = XLEN'('h80000000) + XLEN'(LineBytes);
      pending.delete();
      accepted=0;
      returned=0;
      init_cmu_bcast_defaults();
      init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
      init_pmp_state_defaults(1);
      if (translated) begin
        csr_bcast.priv=`RAPT_PRIV_S;
        csr_bcast.immu_en=1;
        csr_bcast.satp_ppn='h81000;
        pmp_state.pmp_mode_off[0]=0;
        pmp_state.pmp_mode_napot[0]=1;
        pmp_state.pmp_raw_addr[0]='1;
        pmp_state.pmp_napot_mask[0]='1;
        pmp_state.pmp_cfg_r[0]=1;
        pmp_state.pmp_cfg_w[0]=1;
        pmp_state.pmp_cfg_x[0]=1;
      end
      error_va=error_address-(translated ? XLEN'('h40000000) : XLEN'(0));
      ifu_l1i.pc=XLEN'(translated ? 'h40000000 : 'h80000000)+(pattern!=0 ? XLEN'(2):XLEN'(0));
      if (line_end) ifu_l1i.pc = ifu_l1i.pc + XLEN'(LineBytes - 4);
      ifu_l1i.consumed=0;
      ifu_l1i.cancel=0;
      ifu_l1i.invalid=0;
      ifu_l1i.prefetch_valid=0;
      ifu_l1i.prefetch_pc=0;
      l1i_bus.rdata=0;
      l1i_bus.ptw_rerr=0;
      l1i_bus.ptw_rvalid=0;
      tick(4);
      reset = 0;
      if (early) begin
        repeat (30) begin
          if (accepted > 0) break;
          tick(1);
        end
        check(accepted > 0 && returned == 0, "no pending request for overlapped response");
      end else begin
        tick(60);
        check(accepted > 0 && returned == 0 && !l1i_bus.arvalid,
              "failed to stage delayed response after AR sequence");
      end
      permit_response=1;
      saw_instruction=0;
      saw_trap=0;
      cancelled=0;
      repeat (100) begin
        tick(1);
        if (cancel_mode != 0 && !cancelled && dut.second_error_pending) begin
          // Exercise the new retained-error state, not merely cancellation
          // before an error response has arrived. The replacement fetch must
          // not inherit the old halfword's exception.
          cancelled=1;
          inject_error=0;
          error_enabled=0;
          cmu_bcast.flush_pipe=cancel_mode==1;
          cmu_bcast.flush_redirect=cancel_mode==2;
          ifu_l1i.invalid=cancel_mode==3;
          if (cancel_mode == 4) ifu_l1i.pc = XLEN'(translated ? 'h40000022 : 'h80000022);
          if (cancel_mode == 5) begin
            // Reset both ends of this fixture with an occupied error record.
            // Re-fetch the identical PC, keeping the old PC payload in DUT.
            reset = 1;
            pending.delete();
            tick(4);
          end
          tick(1);
          check(!dut.second_error_pending, "cancel/PC change retained old second-word error");
          reset = 0;
          cmu_bcast.flush_pipe=0;
          cmu_bcast.flush_redirect=0;
          ifu_l1i.invalid=0;
        end
        if (ifu_l1i.valid) begin
          if (ifu_l1i.trap) begin
            saw_trap = 1;
            check(error_enabled && !speculative,
                  "speculative word error trapped current instruction");
            check(ifu_l1i.cause == 1 && ifu_l1i.tval == error_va, "fetch error lost cause/address");
          end else begin
            saw_instruction = 1;
            check(!error_enabled || speculative, "errored demand word delivered as instruction");
            // The fetch window is 32 bits, but C.NOP consumes only its low
            // halfword; the following halfword is not part of this instruction.
            if (pattern == 2)
              check(ifu_l1i.inst_n0[15:0] == 16'h0001, "incorrect compressed instruction data");
            else check(ifu_l1i.inst_n0 == GoodInst, "incorrect instruction data");
          end
        end
      end
      if (cancel_mode != 0) check(cancelled, "pending-error cancellation case was not reached");
      if (error_enabled && !speculative)
        check(saw_trap && !saw_instruction, "demand error never reported");
      else check(saw_instruction && !saw_trap, "valid demand blocked by speculative error");
      if (error_enabled && speculative && pattern == 0) begin
        // A failed lookahead must remain absent from the cache. Making it
        // architectural later must request it again and report its own fault.
        accepted_before=accepted;
        ifu_l1i.pc=error_va;
        saw_trap=0;
        repeat (100) begin
          tick(1);
          if (ifu_l1i.valid) begin
            check(ifu_l1i.trap, "failed prefetch became a valid cached instruction");
            check(ifu_l1i.cause == 1 && ifu_l1i.tval == error_va,
                  "later demand lost fault address");
            saw_trap = 1;
          end
        end
        check(saw_trap && accepted > accepted_before, "failed prefetch was not retried on demand");
        // Let the same physical word recover without resetting or invalidating
        // the cache, including any error responses already in flight.
        inject_error=0;
        saw_instruction=0;
        repeat (100) begin
          tick(1);
          if (ifu_l1i.valid && !ifu_l1i.trap) begin
            check(ifu_l1i.inst_n0 == GoodInst, "bad data survived error recovery");
            saw_instruction = 1;
          end
        end
        check(saw_instruction, "fetch did not recover after response errors stopped");
      end
      $display(
          "PASS RESPONSE ERROR enabled=%0d speculative=%0d pattern=%0d early=%0d cancel=%0d translated=%0d line_end=%0d XLEN=%0d",
          error_enabled, speculative, pattern, early, cancel_mode, translated, line_end, XLEN);
    end
  endtask
  // The core refuses a page-table read on the wrong path of a branch. Early recovery
  // changes the PC without a pipeline flush, before or after the L1I reports the fault.
  task automatic refused_walk(input bit early);
    scenario(0, 0, 0, 0, 1);
    ifu_l1i.pc = 0;
    repeat (100) begin
      tick(1);
      if (early ? l1i_bus.ar_ptw : ifu_l1i.valid) break;
    end
    if (early) check(l1i_bus.ar_ptw, "page walk did not start");
    else
      check(ifu_l1i.valid && ifu_l1i.trap && ifu_l1i.cause == 1 && ifu_l1i.tval == 0,
            "refused page-table read did not raise an access fault");
    ifu_l1i.cancel = 1;
    tick(1);
    ifu_l1i.cancel = 0;
    ifu_l1i.pc = 'h40000100;
    repeat (100) begin
      tick(1);
      if (ifu_l1i.valid) break;
    end
    check(ifu_l1i.valid && !ifu_l1i.trap && ifu_l1i.inst_n0 == GoodInst,
          "refused page-table read blocked the next fetch");
    $display("PASS REFUSED WALK early=%0d XLEN=%0d", early, XLEN);
  endtask
  initial begin
    scenario(0, 0);
    refused_walk(0);
    refused_walk(1);
    if ($test$plusargs("SPECULATIVE")) scenario(1, 1);
    else
      for (int translated = 0; translated < 2; translated++)
      for (int early = 0; early < 2; early++) begin
        scenario(0, 0, 1, 1'(early), 1'(translated), 0);
        scenario(0, 1, 2, 1'(early), 1'(translated), 0);
        scenario(1, 0, 0, 1'(early), 1'(translated), 0);
        scenario(1, 1, 0, 1'(early), 1'(translated), 0);
        scenario(1, 0, 1, 1'(early), 1'(translated), 0);
        scenario(1, 1, 2, 1'(early), 1'(translated), 0);
        for (int cancel_mode = 1; cancel_mode <= 5; cancel_mode++)
        scenario(1, 0, 1, 1'(early), 1'(translated), cancel_mode);
      end
    if (!$test$plusargs("SPECULATIVE"))
      for (int translated = 0; translated < 2; translated++)
      for (int mode = 1; mode <= 4; mode++) scenario(1, 0, 1, 0, 1'(translated), mode);
    // Same at the end of a line: the next-line prefetch also requests the
    // following word.
    if (!$test$plusargs("SPECULATIVE"))
      for (int translated = 0; translated < 2; translated++)
      for (int early = 0; early < 2; early++) begin
        scenario(0, 0, 1, 1'(early), 1'(translated), 0, 1);
        scenario(1, 0, 1, 1'(early), 1'(translated), 0, 1);
        scenario(1, 1, 2, 1'(early), 1'(translated), 0, 1);
      end
    $display("PASS: L1I live response error XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_l1i_sret_priv_epoch ----
module tb_l1i_sret_priv_epoch #(
    parameter bit L2Tlb = 0
);
  `include "tb_l1i_epoch_tasks.svh"

  initial begin
    bit saw_user_refill;

    init_inputs();
    tick(4);
    reset = 1'b0;
    tick(2);

    wait_for_ptw_request("S-mode fetch did not start its PTW");
    accept_ptw_request();

    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    csr_bcast.priv = `RAPT_PRIV_U;
    cmu_bcast.flush_redirect = 1'b1;

    return_ptw_pte('0);
    #1;
    check(!dut.ptw_req, "SRET redirect cycle restarted PTW for the old PC under U privilege");
    ifu_l1i.pc = UserTargetPc;
    cmu_bcast.flush_redirect = 1'b0;
    repeat (3) begin
      check(!ifu_l1i.trap, "pre-SRET PTW fault leaked into the post-SRET user fetch");
      check(!ifu_l1i.valid, "pre-SRET PTW response produced a post-SRET instruction");
      tick(1);
    end

    wait_for_ptw_request("post-SRET U-mode target did not restart its PTW");
    accept_ptw_request();
    return_ptw_pte(UserLeafPte);

    saw_user_refill = 1'b0;
    for (int cycle = 0; cycle < 32; cycle++) begin
      #1;
      check(!ifu_l1i.trap, "U-mode executable user PTE was rejected after SRET");
      if (l1i_bus.arvalid && !l1i_bus.ar_ptw) begin
        saw_user_refill = 1'b1;
        check(l1i_bus.araddr[31:12] == (20'h80000 + UserTargetPc[31:12]),
              "post-SRET user PTE translated to the wrong physical page");
        cycle = 32;
      end else begin
        tick(1);
      end
    end
    check(saw_user_refill, "post-SRET U-mode target did not reach instruction-cache refill");

    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    ifu_l1i.pc = RedirectedUserPc;

    l1i_bus.rerr = 1'b1;
    l1i_bus.rready = 1'b1;
    tick(1);
    l1i_bus.rready = 1'b0;
    l1i_bus.rerr = 1'b0;
    #1;
    check(!ifu_l1i.trap, "pre-redirect refill error was attributed to the redirected PC");

    $display("PASS: L1I XLEN=%0d target=%h SRET privilege, PTW epoch, and refill ownership", XLEN,
             UserTargetPc);
    $finish;
  end
endmodule

// ---- tb_l1i_width_window ----
module tb_l1i_width_window #(
    parameter int Ways = `RAPT_L1I_N_WAYS,
    parameter int LineBits = `RAPT_L1I_LINE_LEN
);
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i #(
      .L1I_N_WAYS(Ways),
      .L1I_LINE_LEN(LineBits)
  ) dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .*,
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc()
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  int unsigned requests[$], address;
  function automatic logic [31:0] word_at(input int unsigned addr);
    return ((addr >> 2) & 4095) << 20 | 32'h00000093;
  endfunction
  assign l1i_bus.rready = l1i_bus.arvalid;
  always @(posedge clock)
    if (!reset && l1i_bus.arvalid && l1i_bus.rready) begin
      assert (!l1i_bus.ar_ptw)
      else $fatal(1, "unexpected PTW");
      requests.push_back(l1i_bus.araddr);
    end
  always @(negedge clock) begin
    l1i_bus.rvalid = 0;
    if (!reset && requests.size() != 0) begin
      address = requests.pop_front();
      // AXI word reads occupy the addressed lane of the XLEN-wide data bus.
      l1i_bus.rdata = XLEN'(word_at(address)) << ((XLEN == 64 && address[2]) ? 32 : 0);
      l1i_bus.rvalid = 1;
    end
  end
  int n2_seen = 0;
  logic [4:2] refill_seen = '0;
`ifdef RAPT_FETCH_WIDE
  int n3_seen = 0, n4_seen = 0;
`endif
  task automatic check_pc(input int unsigned pc);
    int unsigned base;
    logic [31:0] assembled, first_word, next_word;
    begin
      @(negedge clock);
      ifu_l1i.pc = pc;
      // Check all valid observations, including SRAM warmup/refill transitions.
      for (int cycle = 0; cycle < 50; cycle++) begin
        @(posedge clock);
        base = pc & 32'hfffffffc;
        first_word = word_at(base);
        next_word = word_at(base + 4);
        assembled = pc[1] ? {next_word[15:0], first_word[31:16]} : first_word;
        if (ifu_l1i.valid) begin
          assert (!ifu_l1i.trap && ifu_l1i.inst_n0[15:0] == assembled[15:0])
          else $fatal(1, "primary word");
        end
        if (ifu_l1i.inst_n1_valid)
          assert (ifu_l1i.inst_n1 == word_at(base + 4))
          else $fatal(1, "n1 wrong address");
        if (ifu_l1i.inst_n2_valid) begin
          n2_seen++;
          if (!(dut.hit_n2 && dut.sram_n2_ready)) refill_seen[2] = 1;
          assert (ifu_l1i.inst_n2 == word_at(base + 8))
          else
            $fatal(
                1,
                "n2 crossed a line with stale tag/data pc=%h got=%h expected=%h",
                pc,
                ifu_l1i.inst_n2,
                word_at(
                    base + 8
                )
            );
        end
`ifdef RAPT_FETCH_WIDE
        if (ifu_l1i.inst_n3_valid) begin
          n3_seen++;
          if (!(dut.hit_n3 && dut.sram_n3_ready)) refill_seen[3] = 1;
          assert (ifu_l1i.inst_n3 == word_at(base + 12))
          else $fatal(1, "n3 crossed a line with stale tag/data pc=%h", pc);
        end
        if (ifu_l1i.inst_n4_valid) begin
          n4_seen++;
          if (!(dut.hit_n4 && dut.sram_n4_ready)) refill_seen[4] = 1;
          assert (ifu_l1i.inst_n4 == word_at(base + 16))
          else $fatal(1, "n4 crossed a line with stale tag/data pc=%h", pc);
        end
`endif
      end
    end
  endtask
  task automatic check_column_alias;
    int unsigned line_bytes, stride, next_line, current_pc, target_pc;
    line_bytes = 4 << LineBits;
    stride = (1 << `RAPT_L1I_LEN) * line_bytes;
    next_line = 'h80000000 + line_bytes;
    // Put the next line in way one and the current line in way zero. A
    // target read supplies next-line data while primary SRAM ownership is
    // still wrong, exercising valid auxiliary data before primary readiness.
    check_pc(next_line + stride);
    check_pc(next_line);
    current_pc = 'h80000000 + line_bytes - 4;
    target_pc = next_line + line_bytes - 4;
    check_pc(current_pc);
    @(negedge clock);
    ifu_l1i.pc = current_pc;
    ifu_l1i.prefetch_valid = 1;
    ifu_l1i.prefetch_pc = target_pc;
    @(posedge clock);
    #1;
    assert (!ifu_l1i.valid)
    else $fatal(1, "primary used the speculative next-line read");
    if (LineBits == 1) begin
      assert (ifu_l1i.inst_n2_valid && ifu_l1i.inst_n2 == word_at(target_pc))
      else $fatal(1, "two-word line lost independent n2 way ownership");
    end
`ifdef RAPT_FETCH_WIDE
    if (LineBits == 2) begin
      assert (ifu_l1i.inst_n4_valid && ifu_l1i.inst_n4 == word_at(target_pc))
      else $fatal(1, "four-word line lost independent n4 way ownership");
    end
`endif
    @(negedge clock);
    ifu_l1i.prefetch_valid = 0;
  endtask
  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = 'h80000000;
    ifu_l1i.consumed = 0;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    l1i_bus.rvalid = 0;
    l1i_bus.rdata = 0;
    l1i_bus.ptw_rerr = 0;
    l1i_bus.ptw_rvalid = 0;
    l1i_bus.rerr = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    check_pc('h80000000);
    if (LineBits <= 2 && Ways > 1) check_column_alias();
    check_pc('h80000038);
    check_pc('h8000003a);
    check_pc('h8000003c);
    check_pc('h8000003e);
    check_pc('h80000040);
    check_pc('h80000034);
`ifdef RAPT_FETCH_WIDE
    check_pc('h80000030);
    check_pc('h80000032);
`endif
    if (LineBits >= 3 && `RAPT_L1I_REFILL_WORDS >= 5) begin
      assert (refill_seen[2])
      else $fatal(1, "n2 missed every cold refill before SRAM readiness");
`ifdef RAPT_FETCH_WIDE
      assert (&refill_seen[4:3])
      else $fatal(1, "wide fetch missed a cold refill before SRAM readiness: %b", refill_seen);
`endif
    end
    if (LineBits >= 2) begin
      assert (n2_seen > 0)
      else $fatal(1, "no valid third-word coverage");
    end
`ifdef RAPT_FETCH_WIDE
    if (LineBits >= 2) begin
      assert (n3_seen > 0)
      else $fatal(1, "wide fetch third lookahead never became valid");
    end
    if (LineBits >= 3) begin
      assert (n4_seen > 0)
      else $fatal(1, "wide fetch fourth lookahead never became valid");
    end
    @(negedge clock);
    ifu_l1i.pc = 'h80000032;
    #1;
    assert (!ifu_l1i.inst_n4_valid)
    else $fatal(1, "wide fetch crossed a line without a second tag mirror");
`endif
    if (`RAPT_PMP_GRANULARITY_LOG2 >= 12) begin
      check_pc('h80000ff8);
      check_pc('h80001000);
    end
    // A locked no-execute region at the third word must suppress lookahead,
    // even though primary and second-word permissions still allow fetching.
    @(negedge clock);
    pmp_state.pmp_mode_off[0] = 0;
    pmp_state.pmp_mode_na4[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
    pmp_state.pmp_mode_napot[0] = `RAPT_PMP_GRANULARITY_LOG2 != 2;
    pmp_state.pmp_napot_mask[0] = (`RAPT_PADDR_BITS - 2)'(
        (1 << (`RAPT_PMP_GRANULARITY_LOG2 - 2)) - 1);
    pmp_state.pmp_cfg_l[0] = 1;
    pmp_state.pmp_cfg_x[0] = 0;
    pmp_state.pmp_raw_addr[0] = $bits(pmp_state.pmp_raw_addr[0])'('h8000003c >> 2);
    if (`RAPT_PMP_GRANULARITY_LOG2 != 2) begin
      pmp_state.pmp_raw_addr[0] = $bits(pmp_state.pmp_raw_addr[0])'('h80001000 >> 2);
      ifu_l1i.pc = 'h80000ff8;
    end else ifu_l1i.pc = 'h80000034;
    #1;
    assert (!ifu_l1i.inst_n2_valid)
    else $fatal(1, "third-word PMP bypass");
`ifdef RAPT_FETCH_WIDE
    ifu_l1i.pc = `RAPT_PMP_GRANULARITY_LOG2 == 2 ? 'h80000030 : 'h80000ff4;
    #1;
    assert (!ifu_l1i.inst_n3_valid)
    else $fatal(1, "fourth-word PMP bypass");
    pmp_state.pmp_raw_addr[0] = $bits(pmp_state.pmp_raw_addr[0])'('h80000010 >> 2);
    if (`RAPT_PMP_GRANULARITY_LOG2 != 2) begin
      pmp_state.pmp_raw_addr[0] = $bits(pmp_state.pmp_raw_addr[0])'('h80001000 >> 2);
      ifu_l1i.pc = 'h80000ff0;
    end else ifu_l1i.pc = 'h80000000;
    #1;
    assert (!ifu_l1i.inst_n4_valid)
    else $fatal(1, "fifth-word PMP bypass");
`endif
    if (`RAPT_PMP_GRANULARITY_LOG2 >= 12) begin
      automatic bit saw_trap = 0;
      check_pc('h80000ff8);
      @(negedge clock);
      ifu_l1i.pc = 'h80001000;
      for (int cycle = 0; cycle < 50; cycle++) begin
        @(posedge clock);
        if (ifu_l1i.valid) begin
          assert (ifu_l1i.trap)
          else $fatal(1, "resident instruction escaped locked page execute denial");
          saw_trap = 1;
        end
      end
      assert (saw_trap)
      else $fatal(1, "denied instruction page never completed with a fault");
    end
    $display("PASS: third-word line boundary, halfword alignment, whole-word PMP gating");
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "L1I window timeout");
  end
endmodule
